//! Tests of the session data module: writer lock, seq after reopen, stale turn, snapshot
//! shape, replay and the resync point of a 10k-item session.

const std = @import("std");
const testing = std.testing;
const session = @import("session.zig");
const store = @import("../store/store.zig");
const protocol = @import("../wire/protocol.zig");
const ids = @import("../wire/ids.zig");
const paths = @import("../platform/paths.zig");
const project = @import("../platform/project.zig");
const files = @import("../settings/files.zig");
const settings_table = @import("../settings/table.zig");
const frame = @import("../wire/frame.zig");
const subagent_db = @import("../subagent/db.zig");
const Run = @import("../subagent/run.zig").Run;
const metric = @import("../metric.zig");

const TestDir = struct {
    tmp: testing.TmpDir,
    folder: [:0]u8,

    fn init() !TestDir {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const folder = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        return .{ .tmp = tmp, .folder = folder };
    }

    fn deinit(t: *TestDir) void {
        testing.allocator.free(t.folder);
        t.tmp.cleanup();
    }

    fn db(t: *TestDir, id: []const u8) ![:0]u8 {
        return session.db_path(testing.allocator, t.folder, id);
    }
};

const T0: i64 = 1767323100000;

fn raw_event(event_type: protocol.EventType, turn: ?[]const u8, data: []const u8) protocol.Event {
    return .{
        .session = "s_1",
        .turn = turn,
        .type = event_type,
        .at = "2026-01-02T03:05:00.000Z",
        .data = .{ .json = data },
    };
}

test "session: a second writer is refused while the first holds the lock" {
    var dir = try TestDir.init();
    defer dir.deinit();
    const path = try dir.db("s_1");
    defer testing.allocator.free(path);
    var first = try session.Writer.open(testing.allocator, testing.io, path, "s_1", T0);
    try testing.expectError(
        error.Busy,
        session.Writer.open(testing.allocator, testing.io, path, "s_1", T0),
    );
    try testing.expect(try session.lock.busy(testing.allocator, testing.io, path));
    first.close();
    var second = try session.Writer.open(testing.allocator, testing.io, path, "s_1", T0);
    second.close();
}

/// The bytes of the database file and of its WAL file (empty when there is none), in `gpa`.
fn file_bytes(gpa: std.mem.Allocator, path: []const u8) ![2][]u8 {
    const limit: std.Io.Limit = .limited(1 << 24);
    const main = try std.Io.Dir.cwd().readFileAlloc(testing.io, path, gpa, limit);
    errdefer gpa.free(main);
    const wal_path = try std.mem.concat(gpa, u8, &.{ path, "-wal" });
    defer gpa.free(wal_path);
    const wal_read = std.Io.Dir.cwd().readFileAlloc(testing.io, wal_path, gpa, limit);
    const wal = wal_read catch |err| switch (err) {
        error.FileNotFound => try gpa.alloc(u8, 0),
        else => |other| return other,
    };
    return .{ main, wal };
}

test "session: the writer lock refuses a second writer before it writes a byte" {
    const gpa = testing.allocator;
    var dir = try TestDir.init();
    defer dir.deinit();
    const path = try dir.db("s_1");
    defer gpa.free(path);
    var first = try session.Writer.open(gpa, testing.io, path, "s_1", T0);
    defer first.close();
    _ = try first.append(T0, raw_event(.@"turn.started", "t_1", "{}"), null);
    const before = try file_bytes(gpa, path);
    defer for (before) |bytes| gpa.free(bytes);
    // A later clock: a write of the second writer would change the meta row.
    const later_open = session.Writer.open(gpa, testing.io, path, "s_1", T0 + 60_000);
    try testing.expectError(error.Busy, later_open);
    const after = try file_bytes(gpa, path);
    defer for (after) |bytes| gpa.free(bytes);
    try testing.expectEqualSlices(u8, before[0], after[0]);
    try testing.expectEqualSlices(u8, before[1], after[1]);
}

// no reference test: git -C odin/ymir grep -n "COMMIT" a0301b53d -- 'src/*_test.odin' has no test
// of a failed COMMIT in the runner's publish (runner.odin:402-425 leaves the lock once).
test "session: a failed commit leaves the connection lock once and the next append goes in" {
    var dir = try TestDir.init();
    defer dir.deinit();
    const path = try dir.db("s_1");
    defer testing.allocator.free(path);
    var writer = try session.Writer.open(testing.allocator, testing.io, path, "s_1", T0);
    defer writer.close();
    try writer.db.exec("CREATE TABLE scratch (n INTEGER PRIMARY KEY)");
    // A write statement stepped and not ended, as the agent thread's RETURNING insert between
    // its step and its finalize: SQLite refuses a COMMIT of the connection while it is active.
    {
        var active = try writer.db.prepare("INSERT INTO scratch DEFAULT VALUES RETURNING n");
        defer active.finalize();
        try testing.expect(try active.step());
        try testing.expectError(
            error.Store,
            writer.append(T0, raw_event(.@"turn.started", "t_1", "{}"), null),
        );
    }
    try testing.expectEqual(
        @as(i64, 1),
        try writer.append(T0, raw_event(.@"turn.started", "t_1", "{}"), null),
    );
}

test "session: an append after a row written outside the writer goes on after the last seq" {
    var dir = try TestDir.init();
    defer dir.deinit();
    const path = try dir.db("s_1");
    defer testing.allocator.free(path);
    var writer = try session.Writer.open(testing.allocator, testing.io, path, "s_1", T0);
    defer writer.close();
    try testing.expectEqual(
        @as(i64, 1),
        try writer.append(T0, raw_event(.@"turn.started", "t_1", "{}"), null),
    );
    try writer.db.exec("INSERT INTO event (seq, type, turn, item, author, at, data) " ++
        "VALUES (2, 'turn.completed', 't_1', '', '', 0, '{}'), " ++
        "(3, 'turn.started', 't_2', '', '', 0, '{}')");
    try testing.expectEqual(@as(i64, 1), writer.last_seq);
    try testing.expectEqual(
        @as(i64, 4),
        try writer.append(T0, raw_event(.@"turn.completed", "t_2", "{}"), null),
    );
    try testing.expectEqual(@as(i64, 4), writer.last_seq);
    try testing.expectEqualStrings(
        \\{"seq":4,"session":"s_1","turn":"t_2","type":"turn.completed","at":"2026-01-02T03:05:00.000Z","data":{}}
    , writer.params_json());
    try testing.expectEqual(
        @as(i64, 5),
        try writer.append(T0, raw_event(.@"turn.started", "t_3", "{}"), null),
    );
}

test "session: seq goes on after a reopen; meta keeps its first created" {
    var dir = try TestDir.init();
    defer dir.deinit();
    const path = try dir.db("s_1");
    defer testing.allocator.free(path);
    {
        var writer = try session.Writer.open(testing.allocator, testing.io, path, "s_1", T0);
        defer writer.close();
        try testing.expectEqual(@as(i64, 0), writer.last_seq);
        try testing.expectEqual(
            @as(i64, 1),
            try writer.append(T0, raw_event(.@"turn.started", "t_1", "{}"), null),
        );
        const item: protocol.Item = .{
            .id = "it_1",
            .turn = "t_1",
            .kind = .user_message,
            .status = .completed,
            .at = "A",
            .data = .{ .json = "{\"text\":\"hi\"}" },
        };
        var event = raw_event(.@"item.completed", "t_1", "{}");
        event.item = "it_1";
        try testing.expectEqual(@as(i64, 2), try writer.append(T0, event, item));
        try testing.expectEqualStrings(
            \\{"seq":2,"session":"s_1","turn":"t_1","item":"it_1","type":"item.completed","at":"2026-01-02T03:05:00.000Z","data":{}}
        , writer.params_json());
    }
    var writer = try session.Writer.open(testing.allocator, testing.io, path, "s_1", T0 + 999);
    defer writer.close();
    try testing.expectEqual(@as(i64, 2), writer.last_seq);
    try testing.expectEqual(T0, writer.created_ms);
    try testing.expectEqual(
        @as(i64, 3),
        try writer.append(T0, raw_event(.@"turn.completed", "t_1", "{}"), null),
    );
}

test "session: the last turn.started without turn.completed is stale" {
    var dir = try TestDir.init();
    defer dir.deinit();
    const path = try dir.db("s_1");
    defer testing.allocator.free(path);
    var writer = try session.Writer.open(testing.allocator, testing.io, path, "s_1", T0);
    defer writer.close();
    var buffer: [64]u8 = undefined;
    try testing.expect(try writer.stale_turn(&buffer) == null);
    try testing.expect(!try session.last_turn_running(path));
    _ = try writer.append(T0, raw_event(.@"turn.started", "t_1", "{}"), null);
    _ = try writer.append(T0, raw_event(.@"turn.completed", "t_1", "{}"), null);
    try testing.expect(try writer.stale_turn(&buffer) == null);
    _ = try writer.append(T0, raw_event(.@"turn.started", "t_2", "{}"), null);
    try testing.expectEqualStrings("t_2", (try writer.stale_turn(&buffer)).?);
    try testing.expect(try session.last_turn_running(path));
}

test "session: rfc3339 with milliseconds" {
    var buffer: [24]u8 = undefined;
    try testing.expectEqualStrings("2026-01-02T03:05:00.000Z", session.rfc3339_ms(&buffer, T0));
    try testing.expectEqualStrings("1970-01-01T00:00:00.007Z", session.rfc3339_ms(&buffer, 7));
}

/// Writes `cycles` cycles of six durable events as a runner leaves them: a turn with a
/// prompt, reasoning, a tool call with a 4 KB output, an answer and the turn's end.
fn write_cycles(path: [:0]const u8, id: []const u8, cycles: u32) !void {
    var refusal: store.Refusal = .{};
    var db = try store.open(.session, path, .read_write, &refusal);
    defer db.close();
    const gpa = testing.allocator;
    const prompt = try repeat("Please change the parser so it reads the new format. ", 4);
    defer gpa.free(prompt);
    const think = try repeat("I should read the file first and then edit it carefully. ", 9);
    defer gpa.free(think);
    const text = try repeat("The parser now reads the new format; the tests pass. ", 20);
    defer gpa.free(text);
    const output = try repeat("    line of source code with \"quotes\" and a tab\there\n", 80);
    defer gpa.free(output);

    try db.exec("BEGIN");
    {
        var meta = try db.prepare("INSERT INTO meta (k, id, created) VALUES (0, ?, ?)");
        defer meta.finalize();
        try meta.bind_text(1, id);
        try meta.bind_int(2, T0);
        _ = try meta.step();
    }
    var event = try db.prepare("INSERT INTO event (seq, type, turn, item, author, at, data) " ++
        "VALUES (?1, ?2, ?3, ?4, '', ?5, " ++
        "json_object('seq', ?1, 'session', (SELECT id FROM meta), 'turn', ?3, 'item', ?4, " ++
        "'type', ?2, " ++
        "'at', strftime('%Y-%m-%dT%H:%M:%fZ', ?5 / 1000.0, 'unixepoch'), 'data', json(?6)))");
    defer event.finalize();
    var item = try db.prepare("INSERT INTO item (id, seq, kind, data) VALUES (?, ?, ?, json(?))");
    defer item.finalize();
    var seq: i64 = 0;
    var buffer: std.Io.Writer.Allocating = .init(gpa);
    defer buffer.deinit();
    var item_buffer: std.Io.Writer.Allocating = .init(gpa);
    defer item_buffer.deinit();
    var cycle: u32 = 0;
    while (cycle < cycles) : (cycle += 1) {
        var turn_buffer: [16]u8 = undefined;
        const turn = try std.mem.print(&turn_buffer, "t_{d}", .{cycle + 1});
        const n = cycle * 4;
        buffer.clearRetainingCapacity();
        try buffer.writer.print(
            "{{\"id\":\"{s}\",\"status\":\"running\",\"input_item\":\"it_{d}\"}}",
            .{ turn, n + 1 },
        );
        try put_event(&event, &seq, "turn.started", turn, "", buffer.written());
        var kind_index: u32 = 0;
        while (kind_index < 4) : (kind_index += 1) {
            buffer.clearRetainingCapacity();
            const w = &buffer.writer;
            const kind = switch (kind_index) {
                0 => "user_message",
                1 => "reasoning",
                2 => "tool_call",
                else => "agent_message",
            };
            switch (kind_index) {
                0 => {
                    try w.writeAll("{\"text\":");
                    try write_quoted(w, prompt);
                    try w.writeAll(",\"mode\":\"queue\",\"client\":\"bench\"}");
                },
                1 => {
                    try w.writeAll("{\"text\":");
                    try write_quoted(w, think);
                    try w.writeByte('}');
                },
                2 => {
                    try w.print(
                        "{{\"tool\":\"read\",\"args\":{{\"path\":\"src/f{d}.odin\"}},\"output\":",
                        .{cycle},
                    );
                    try write_quoted(w, output);
                    try w.writeByte('}');
                },
                else => {
                    try w.writeAll("{\"text\":");
                    try write_quoted(w, text);
                    try w.writeByte('}');
                },
            }
            var id_buffer: [24]u8 = undefined;
            const item_id = try std.mem.print(&id_buffer, "it_{d}", .{n + 1 + kind_index});
            item_buffer.clearRetainingCapacity();
            try item_buffer.writer.print("{{\"id\":\"{s}\",\"turn\":\"{s}\",\"kind\":\"{s}\",\"s" ++
                "tatus\":\"completed\",\"data\":{s}}}", .{ item_id, turn, kind, buffer.written() });
            item.reset();
            try item.bind_text(1, item_id);
            try item.bind_int(2, seq + 1);
            try item.bind_text(3, kind);
            try item.bind_text(4, item_buffer.written());
            _ = try item.step();
            try put_event(&event, &seq, "item.completed", turn, item_id, item_buffer.written());
        }
        try put_event(&event, &seq, "turn.completed", turn, "", "{\"status\":\"completed\",\"usa" ++
            "ge\":" ++
            "{\"input\":1000,\"output\":200,\"cache_read\":0,\"cache_write\":0,\"cost\":0.01}}");
    }
    try db.exec("COMMIT");
}

fn put_event(
    statement: *@import("../store/sqlite.zig").Statement,
    seq: *i64,
    event_type: []const u8,
    turn: []const u8,
    item: []const u8,
    data: []const u8,
) !void {
    seq.* += 1;
    statement.reset();
    try statement.bind_int(1, seq.*);
    try statement.bind_text(2, event_type);
    try statement.bind_text(3, turn);
    try statement.bind_text(4, item);
    try statement.bind_int(5, T0 + seq.*);
    try statement.bind_text(6, data);
    _ = try statement.step();
}

fn write_quoted(w: *std.Io.Writer, text: []const u8) !void {
    try @import("../wire/codec.zig").write_string(w, text);
}

fn repeat(text: []const u8, count: u32) ![]u8 {
    const out = try testing.allocator.alloc(u8, text.len * count);
    for (0..count) |i| @memcpy(out[i * text.len ..][0..text.len], text);
    return out;
}

test "session: a 10k-item replay ends in resync at event 6321 of 15000" {
    var dir = try TestDir.init();
    defer dir.deinit();
    const path = try dir.db("imp10k");
    defer testing.allocator.free(path);
    try std.Io.Dir.cwd().createDirPath(testing.io, std.fs.path.dirname(path).?);
    try write_cycles(path, "imp10k", 2500);

    // The read includes the event that crosses the output limit; the host sends the events
    // that fit and then `resync` at the last one sent: 6321, then 12627, then the end.
    const expected = [_]struct { after: i64, cursor: i64, fits: i64, more: bool }{
        .{ .after = 0, .cursor = 6322, .fits = 6321, .more = true },
        .{ .after = 6321, .cursor = 12628, .fits = 12627, .more = true },
        .{ .after = 12627, .cursor = 15000, .fits = 15000, .more = false },
    };
    for (expected) |case| {
        var result = try session.read_subscribe(
            testing.allocator,
            .{ .db_path = path, .session = "imp10k", .project_id = "p", .after_seq = case.after },
        );
        defer result.deinit(testing.allocator);
        try testing.expectEqual(session.Failure.none, result.failure);
        try testing.expectEqual(@as(i64, 15000), result.last_seq);
        try testing.expectEqual(case.cursor, result.cursor);
        try testing.expectEqual(case.more, result.more);
        try testing.expectEqual(@as(usize, @intCast(case.cursor - case.after)), result.events.len);
        try testing.expectEqual(case.after + 1, result.events[0].seq);
        try testing.expect(std.mem.startsWith(u8, result.events[0].line, session.EVENT_PREFIX ++
            "{\"seq\":"));
        try testing.expect(result.snapshot.len == 0);
        var bytes: u64 = 0;
        var fits: i64 = case.after;
        for (result.events) |event| {
            bytes += event.line.len + 1;
            if (bytes > @import("../wire/frame.zig").OUTPUT_BYTES_MAX) break;
            fits = event.seq;
        }
        try testing.expectEqual(case.fits, fits);
    }
}

test "session: a cancelled read stops a full snapshot before its statements" {
    var dir = try TestDir.init();
    defer dir.deinit();
    const path = try dir.db("s_1");
    defer testing.allocator.free(path);
    var writer = try session.Writer.open(testing.allocator, testing.io, path, "s_1", T0);
    defer writer.close();
    _ = try writer.append(T0, raw_event(.@"turn.started", "t_1", "{\"id\":\"t_1\"}"), null);
    var cancelled: std.atomic.Value(bool) = .init(true);
    var result = try session.read_subscribe(testing.allocator, .{
        .db_path = path,
        .session = "s_1",
        .project_id = "p_1",
        .full = true,
        .runner_ready = true,
        .cancelled = &cancelled,
    });
    defer result.deinit(testing.allocator);
    try testing.expectEqual(session.Failure.read, result.failure);
    try testing.expectEqualStrings("", result.snapshot);
    cancelled.store(false, .release);
    var full = try session.read_subscribe(testing.allocator, .{
        .db_path = path,
        .session = "s_1",
        .project_id = "p_1",
        .full = true,
        .cancelled = &cancelled,
    });
    defer full.deinit(testing.allocator);
    try testing.expectEqual(session.Failure.none, full.failure);
}

test "session: snapshot shape, cut, turn only when running, read while a writer holds the file" {
    var dir = try TestDir.init();
    defer dir.deinit();
    const path = try dir.db("s_1");
    defer testing.allocator.free(path);
    var writer = try session.Writer.open(testing.allocator, testing.io, path, "s_1", T0);
    defer writer.close();

    {
        var result = try session.read_subscribe(
            testing.allocator,
            .{ .db_path = path, .session = "s_1", .project_id = "p_1" },
        );
        defer result.deinit(testing.allocator);
        try testing.expectEqual(session.Failure.none, result.failure);
        try testing.expectEqualStrings(
            \\{"snapshot_seq":0,"session":{"id":"s_1","project":"p_1","title":"","created_at":"2026-01-02T03:05:00.000Z","status":"idle","settings_rev":0,"last_seq":0}}
        , result.snapshot);
    }

    _ = try writer.append(T0, raw_event(.@"turn.started", "t_1", "{\"id\":\"t_1\"}"), null);
    var index: u32 = 0;
    while (index < 201) : (index += 1) {
        var id_buffer: [16]u8 = undefined;
        const id = try std.mem.print(&id_buffer, "it_{d}", .{index + 1});
        const item: protocol.Item = .{
            .id = id,
            .kind = .agent_message,
            .status = .completed,
            .at = "A",
            .data = .{ .json = "{}" },
        };
        var event = raw_event(.@"item.completed", "t_1", "{}");
        event.item = id;
        _ = try writer.append(T0, event, item);
    }
    // The queue comes from its table, not from the last queue.updated.
    _ = try writer.append(T0, raw_event(.@"queue.updated", "t_1", "[{\"id\":\"q_0\"}]"), null);
    try insert_queued(writer.db, "q_1");

    var running = try session.read_subscribe(
        testing.allocator,
        .{ .db_path = path, .session = "s_1", .project_id = "p_1", .runner_ready = true },
    );
    defer running.deinit(testing.allocator);
    try testing.expectEqual(session.Failure.none, running.failure);
    try testing.expectEqual(@as(i64, 203), running.last_seq);
    const snapshot = running.snapshot;
    try testing.expect(std.mem.startsWith(u8, snapshot,
        \\{"snapshot_seq":203,"session":{"id":"s_1","project":"p_1","title":"","created_at":"2026-01-02T03:05:00.000Z","status":"running","settings_rev":0,"last_seq":203},"turn":{"id":"t_1"},"items":[{"id":"it_2",
    ));
    try testing.expect(std.mem.endsWith(
        u8,
        snapshot,
        "{\"id\":\"it_201\",\"kind\":\"agent_message\",\"status\":\"completed\",\"at\":\"A\"," ++
            "\"data\":{}}],\"queue\":[{\"id\":\"q_1\",\"author\":{\"id\":\"u\",\"name\":\"U\"," ++
            "\"via\":\"local\"},\"text\":\"wait\",\"mode\":\"steer\"," ++
            "\"at\":\"2026-01-02T03:05:00.000Z\",\"image_count\":1}],\"history_cursor\":\"3\"}",
    ));
    try testing.expectEqual(
        @as(usize, 200),
        std.mem.count(u8, snapshot, "\"kind\":\"agent_message\""),
    );

    var idle = try session.read_subscribe(testing.allocator, .{
        .db_path = path,
        .session = "s_1",
        .project_id = "p_1",
        .runner_ready = false,
        .full = true,
    });
    defer idle.deinit(testing.allocator);
    try testing.expect(std.mem.find(u8, idle.snapshot, "\"status\":\"idle\"") != null);
    // Prompts can wait with no turn: while a user command runs, or after the runner ended.
    try testing.expect(std.mem.find(u8, idle.snapshot, "\"queue\":[{\"id\":\"q_1\",") != null);
    try testing.expect(std.mem.find(u8, idle.snapshot, "\"turn\"") == null);
    try testing.expect(std.mem.find(u8, idle.snapshot, "history_cursor") == null);
    try testing.expectEqual(
        @as(usize, 201),
        std.mem.count(u8, idle.snapshot, "\"kind\":\"agent_message\""),
    );

    // A cursor past the cutoff gets a snapshot; a cursor at it gets an empty replay.
    var past = try session.read_subscribe(
        testing.allocator,
        .{ .db_path = path, .session = "s_1", .project_id = "p_1", .after_seq = 900 },
    );
    defer past.deinit(testing.allocator);
    try testing.expect(past.snapshot.len > 0);
    var at = try session.read_subscribe(
        testing.allocator,
        .{ .db_path = path, .session = "s_1", .project_id = "p_1", .after_seq = 203 },
    );
    defer at.deinit(testing.allocator);
    try testing.expectEqual(session.Failure.none, at.failure);
    try testing.expectEqual(@as(usize, 0), at.events.len);
    try testing.expect(!at.more);
}

fn insert_queued(db: session.Db, id: []const u8) !void {
    var statement = try db.prepare("INSERT INTO queue (pos, mode, author, text, images, at) " ++
        "VALUES (1, 'steer', json_object('item', ?, 'author', json_object('id', 'u', " ++
        "'name', 'U', 'via', 'local')), 'wait', '[{}]', ?)");
    defer statement.finalize();
    try statement.bind_text(1, id);
    try statement.bind_int(2, T0);
    _ = try statement.step();
}

test "session: the snapshot queue leaves out the prompt of the running turn and a shown prompt" {
    var dir = try TestDir.init();
    defer dir.deinit();
    const path = try dir.db("s_1");
    defer testing.allocator.free(path);
    var writer = try session.Writer.open(testing.allocator, testing.io, path, "s_1", T0);
    defer writer.close();
    for ([_][]const u8{ "q_1", "q_2", "q_3" }) |id| try insert_queued(writer.db, id);
    // Rows that no runner wrote do not fail the snapshot.
    try writer.db.exec("INSERT INTO queue (pos, mode, author, text, images, at) VALUES " ++
        "(0, 'steer', '', 'bad', '[]', 1), (0, 'steer', '{\"item\":\"q_4\"}', 'bad', '[]', 1), " ++
        "(0, 'steer', '{', 'bad', '[]', 1)");
    // The runner deletes a row only after its user item is saved.
    const started = "{\"id\":\"t_1\",\"input_item\":\"q_1\"}";
    _ = try writer.append(T0, raw_event(.@"turn.started", "t_1", started), null);
    var event = raw_event(.@"item.completed", "t_1", "{}");
    event.item = "q_2";
    _ = try writer.append(T0, event, protocol.Item{
        .id = "q_2",
        .kind = .user_message,
        .status = .completed,
        .at = "A",
        .data = .{ .json = "{}" },
    });
    const offered = "[{\"id\":\"q_3\",\"handoff\":\"offered\"}]";
    _ = try writer.append(T0, raw_event(.@"queue.updated", "t_1", offered), null);
    // With no runner the turn ended: a new runner restores the prompt that has no item.
    for ([_]bool{ true, false }) |runner_ready| {
        var read = try session.read_subscribe(testing.allocator, .{
            .db_path = path,
            .session = "s_1",
            .project_id = "p_1",
            .runner_ready = runner_ready,
        });
        defer read.deinit(testing.allocator);
        try testing.expectEqual(session.Failure.none, read.failure);
        const queue = read.snapshot[std.mem.find(u8, read.snapshot, "\"queue\":").?..];
        try testing.expectEqual(!runner_ready, std.mem.find(u8, queue, "\"q_1\"") != null);
        try testing.expect(std.mem.find(u8, queue, "\"q_2\"") == null);
        try testing.expect(std.mem.find(u8, queue, "\"q_3\"") != null);
        try testing.expect(std.mem.find(u8, queue, "\"bad\"") == null);
        const handoffs = std.mem.count(u8, queue, "\"handoff\":\"offered\"");
        try testing.expectEqual(@intFromBool(runner_ready), handoffs);
    }
}

test "session: the snapshot has a turn only when its turn.started is at most the snapshot seq; a later one comes as an event" {
    var dir = try TestDir.init();
    defer dir.deinit();
    const path = try dir.db("s_1");
    defer testing.allocator.free(path);
    var writer = try session.Writer.open(testing.allocator, testing.io, path, "s_1", T0);
    defer writer.close();
    _ = try writer.append(T0, raw_event(.@"turn.started", "t_1", "{\"id\":\"t_1\"}"), null);
    _ = try writer.append(T0, raw_event(.@"turn.completed", "t_1", "{}"), null);

    var before = try session.read_subscribe(
        testing.allocator,
        .{ .db_path = path, .session = "s_1", .project_id = "p_1", .runner_ready = true },
    );
    defer before.deinit(testing.allocator);
    try testing.expectEqual(session.Failure.none, before.failure);
    try testing.expectEqual(@as(i64, 2), before.cursor);
    try testing.expect(std.mem.find(u8, before.snapshot, "\"turn\"") == null);

    // The next turn starts after the snapshot: the client gets it as an event after its cursor.
    _ = try writer.append(T0, raw_event(.@"turn.started", "t_2", "{\"id\":\"t_2\"}"), null);
    var replay = try session.read_subscribe(testing.allocator, .{
        .db_path = path,
        .session = "s_1",
        .project_id = "p_1",
        .runner_ready = true,
        .after_seq = before.cursor,
    });
    defer replay.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), replay.events.len);
    try testing.expectEqual(@as(i64, 3), replay.events[0].seq);
    try testing.expect(std.mem.find(
        u8,
        replay.events[0].line,
        "\"type\":\"turn.started\"",
    ) != null);

    // A snapshot at or past that seq has the turn.
    var after = try session.read_subscribe(
        testing.allocator,
        .{ .db_path = path, .session = "s_1", .project_id = "p_1", .runner_ready = true },
    );
    defer after.deinit(testing.allocator);
    try testing.expect(std.mem.find(u8, after.snapshot, "\"snapshot_seq\":3,") != null);
    try testing.expect(std.mem.find(u8, after.snapshot, "\"turn\":{\"id\":\"t_2\"}") != null);
}

test "session: a plain folder owns its session and rejects a bad id" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    const root = try @import("safe_root").create(gpa, io, null);
    defer gpa.free(root);
    defer std.Io.Dir.cwd().deleteTree(io, root) catch |err|
        std.log.warn("session test: {s}: {t}", .{ root, err });
    const real = try paths.real_path(gpa, io, root);
    defer gpa.free(real);
    // Do not create project state if this machine has a git root above its temp folder.
    const probe: paths.FileSystemProbe = .{ .io = io };
    const found = try paths.project_root(gpa, .native, real, probe.probe());
    defer gpa.free(found);
    try testing.expectEqualStrings(real, found);
    var resolved = try project.resolve(gpa, io, root, true);
    defer resolved.deinit(gpa);
    try testing.expectEqualStrings(real, resolved.root);
    try testing.expect(project.valid_id(&resolved.id));
    for ([_][]const u8{ "", "../x", "a/b", "a.b" }) |id| {
        try testing.expectError(error.BadName, session.db_path(gpa, resolved.root, id));
    }
    const id = "2026-11-11_abc-123";
    const path = try session.db_path(gpa, resolved.root, id);
    defer gpa.free(path);
    var writer = try session.Writer.open(gpa, io, path, id, T0);
    defer writer.close();
    const seq = try writer.append(T0, raw_event(.@"turn.started", "t_1", "{}"), null);
    try testing.expectEqual(1, seq);
    const folder = try std.Io.Dir.openDirAbsolute(io, real, .{});
    defer folder.close(io);
    try folder.access(io, ".ymir/local/sessions/2026-11-11_abc-123/session.db", .{});
}

test "session: a bad session id is refused; a good one gets session.db at its path; host.db opens read-write, then read-only" {
    const gpa = testing.allocator;
    var dir = try TestDir.init();
    defer dir.deinit();
    for ([_][]const u8{ "", "../x", "a/b", "a.b" }) |bad| {
        try testing.expect(!ids.valid_session_id(bad));
    }
    // The path of a session never leaves its project's sessions folder.
    for ([_][]const u8{ "", "../x", "a/b", "..", ".", "a.b" }) |bad| {
        try testing.expectError(error.BadName, session.db_path(gpa, dir.folder, bad));
    }
    try testing.expectError(error.FileNotFound, dir.tmp.dir.statFile(testing.io, ".ymir", .{}));

    const id = "2026-11-11_abc-123";
    try testing.expect(ids.valid_session_id(id));
    const path = try dir.db(id);
    defer gpa.free(path);
    {
        var writer = try session.Writer.open(gpa, testing.io, path, id, T0);
        defer writer.close();
        try testing.expectEqual(
            @as(i64, 1),
            try writer.append(T0, raw_event(.@"turn.started", "t_1", "{}"), null),
        );
        try testing.expectEqual(store.schema.of(.session).version, try writer.db.user_version());
    }
    _ = try dir.tmp.dir.statFile(
        testing.io,
        ".ymir/local/sessions/2026-11-11_abc-123/session.db",
        .{},
    );

    try dir.tmp.dir.createDirPath(testing.io, "home/.ymir");
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const host_path = try std.mem.printSentinel(
        &buffer,
        "{s}/home/.ymir/host.db",
        .{dir.folder},
        0,
    );
    var refusal: store.Refusal = .{};
    {
        var db = try store.open(.host, host_path, .read_write, &refusal);
        defer db.close();
        try db.exec("INSERT INTO project (id, root, seen) VALUES ('p_1', '/r', 1)");
    }
    var read_only = try store.open(.host, host_path, .read_only, &refusal);
    defer read_only.close();
    var count = try read_only.prepare("SELECT count(*) FROM project");
    defer count.finalize();
    try testing.expect(try count.step());
    try testing.expectEqual(@as(i64, 1), count.column_int(0));
    try testing.expectError(error.ReadOnly, read_only.exec("DELETE FROM project"));
}

/// The count of the first column of `sql`'s first row.
fn count_of(db: store.Db, sql: []const u8) !i64 {
    var statement = try db.prepare(sql);
    defer statement.finalize();
    try testing.expect(try statement.step());
    return statement.column_int(0);
}

test "session: a project opens read-only only after a read-write open made it; read-only reads keep the id and write nothing" {
    const gpa = testing.allocator;
    var dir = try TestDir.init();
    defer dir.deinit();
    // A .git entry makes the temporary folder the project root, not the repository around it.
    try dir.tmp.dir.createDirPath(testing.io, ".git");
    try dir.tmp.dir.createDirPath(testing.io, "sub");
    const db_path = try paths.project_file(gpa, .native, dir.folder, .project_db);
    defer gpa.free(db_path);
    const db_path_z = try gpa.dupeSentinel(u8, db_path, 0);
    defer gpa.free(db_path_z);

    // Read-only before any state: nothing is made.
    try testing.expectError(error.NoId, project.resolve(gpa, testing.io, dir.folder, false));
    var refusal: store.Refusal = .{};
    try testing.expectError(error.CantOpen, store.open(.project, db_path_z, .read_only, &refusal));
    try testing.expectError(error.FileNotFound, dir.tmp.dir.statFile(testing.io, ".ymir", .{}));

    // Read-write from a folder inside the project.
    const sub = try std.mem.concat(gpa, u8, &.{ dir.folder, "/sub" });
    defer gpa.free(sub);
    var made = try project.resolve(gpa, testing.io, sub, true);
    defer made.deinit(gpa);
    try testing.expectEqualStrings(dir.folder, made.root);
    {
        var db = try store.open(.project, db_path_z, .read_write, &refusal);
        defer db.close();
        try testing.expectEqual(store.schema.of(.project).version, try db.user_version());
        try db.exec("INSERT INTO session (id, kind, created) VALUES ('s1', 'user', 1)");
    }

    var again = try project.resolve(gpa, testing.io, dir.folder, false);
    defer again.deinit(gpa);
    try testing.expectEqualStrings(&made.id, &again.id);
    var read_only = try store.open(.project, db_path_z, .read_only, &refusal);
    defer read_only.close();
    try testing.expect(!refusal.newer());
    try testing.expectEqual(@as(i64, 1), try count_of(read_only, "SELECT count(*) FROM session"));
    try testing.expectError(
        error.ReadOnly,
        read_only.exec("INSERT INTO session (id, kind, created) VALUES ('s2', 'user', 1)"),
    );

    // A read of a session that does not exist never makes it.
    const session_path = try dir.db("s2");
    defer gpa.free(session_path);
    var result = try session.read_subscribe(gpa, .{
        .db_path = session_path,
        .session = "s2",
        .project_id = &made.id,
    });
    defer result.deinit(gpa);
    try testing.expectEqual(session.Failure.read, result.failure);
    try testing.expectError(
        error.FileNotFound,
        dir.tmp.dir.statFile(testing.io, ".ymir/local/sessions/s2", .{}),
    );
}

test "session: a read-only project folder gets no id and no .ymir folder" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var dir = try TestDir.init();
    defer dir.deinit();
    try dir.tmp.dir.createDirPath(testing.io, "locked/.git");
    const locked = try std.mem.concat(gpa, u8, &.{ dir.folder, "/locked" });
    defer gpa.free(locked);
    try dir.tmp.dir.setFilePermissions(testing.io, "locked", .fromMode(0o555), .{});
    defer dir.tmp.dir.setFilePermissions(testing.io, "locked", .fromMode(0o755), .{}) catch {};
    try testing.expectError(error.ReadOnly, project.resolve(gpa, testing.io, locked, true));
    try testing.expectError(
        error.FileNotFound,
        dir.tmp.dir.statFile(testing.io, "locked/.ymir", .{}),
    );
}

test "session: settings go to the project's local file and the session's file, never to a setting row; bad values and scopes are refused" {
    const gpa = testing.allocator;
    var dir = try TestDir.init();
    defer dir.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    const cwd = std.Io.Dir.cwd();
    try dir.tmp.dir.createDirPath(io, ".ymir/local");
    const db_path = try gpa.dupeSentinel(
        u8,
        try paths.project_file(arena, .native, dir.folder, .project_db),
        0,
    );
    defer gpa.free(db_path);
    var refusal: store.Refusal = .{};
    var project_db = try store.open(.project, db_path, .read_write, &refusal);
    defer project_db.close();
    const session_path = try dir.db("alice");
    defer gpa.free(session_path);
    var writer = try session.Writer.open(gpa, io, session_path, "alice", T0);
    defer writer.close();

    // The layers are the files: the project's local file and the one next to session.db.
    const local = try paths.project_file(arena, .native, dir.folder, .local_settings);
    const own = try paths.run_file(arena, .native, dir.folder, .session_settings, "alice");
    try testing.expectEqualStrings(
        try std.mem.concat(arena, u8, &.{ dir.folder, "/.ymir/local/settings.json" }),
        local,
    );
    try testing.expectEqualStrings(
        try std.mem.concat(arena, u8, &.{
            dir.folder,
            "/.ymir/local/sessions/alice/settings.json",
        }),
        own,
    );

    try testing.expect(
        try files.write(
            arena,
            io,
            cwd,
            local,
            .project,
            &.{.{ .key = "model", .value = "\"a/b\"" }},
        ) == null,
    );
    try testing.expect(
        try files.write(
            arena,
            io,
            cwd,
            own,
            .session,
            &.{.{ .key = "model", .value = "\"a/c\"" }},
        ) == null,
    );
    try testing.expect(
        try files.write(
            arena,
            io,
            cwd,
            local,
            .project,
            &.{.{ .key = "env", .value = "{\"X\": \"3\"}" }},
        ) == null,
    );
    // A new file is ZON, next to the JSON path that names the layer.
    const local_zon = try std.mem.concat(arena, u8, &.{ dir.folder, "/.ymir/local/settings.zon" });
    const own_zon = try std.mem.concat(arena, u8, &.{
        dir.folder,
        "/.ymir/local/sessions/alice/settings.zon",
    });
    const limit: std.Io.Limit = .limited(files.FILE_BYTES_MAX);
    const local_bytes = try cwd.readFileAlloc(io, local_zon, arena, limit);
    const own_bytes = try cwd.readFileAlloc(io, own_zon, arena, limit);

    const Refused = struct {
        path: []const u8,
        layer: settings_table.Layer,
        key: []const u8,
        value: ?[]const u8,
        text: []const u8,
    };
    const refused = [_]Refused{
        .{
            .path = own,
            .layer = .session,
            .key = "env",
            .value = "{\"X\": \"2\"}",
            .text = "the session layer may not set \"env\"",
        },
        .{
            .path = local,
            .layer = .project,
            .key = "bad",
            .value = "not json",
            .text = "\"bad\": the value is not JSON",
        },
        .{
            .path = local,
            .layer = .project,
            .key = "bad",
            .value = "1e400",
            .text = "\"bad\": the value is not JSON",
        },
        .{
            .path = own,
            .layer = .session,
            .key = "x-ymir/start",
            .value = "{}",
            .text = "x-ymir/start: not stored (Bad_Value)",
        },
        .{
            .path = local,
            .layer = .project,
            .key = "subagents_budget",
            .value = "{}",
            .text = "\"subagents_budget\": this setting was removed and is not read",
        },
        .{
            .path = own,
            .layer = .session,
            .key = "subagents_budget",
            .value = "{}",
            .text = "\"subagents_budget\": this setting was removed and is not read",
        },
        .{
            .path = local,
            .layer = .project,
            .key = "subagents_budget",
            .value = null,
            .text = "\"subagents_budget\": this setting was removed and is not read",
        },
        .{
            .path = own,
            .layer = .session,
            .key = "subagents_budget",
            .value = null,
            .text = "\"subagents_budget\": this setting was removed and is not read",
        },
    };
    for (refused) |case| {
        const text = (try files.write(
            arena,
            io,
            cwd,
            case.path,
            case.layer,
            &.{.{ .key = case.key, .value = case.value }},
        )).?;
        const file = if (case.layer == .session) own_zon else local_zon;
        try testing.expectEqualStrings(
            try std.mem.concat(arena, u8, &.{ file, ": ", case.text }),
            text,
        );
    }
    // A refusal writes no byte, and no write makes the JSON file.
    try testing.expectEqualStrings(
        local_bytes,
        try cwd.readFileAlloc(io, local_zon, arena, limit),
    );
    try testing.expectEqualStrings(own_bytes, try cwd.readFileAlloc(io, own_zon, arena, limit));
    try testing.expectError(error.FileNotFound, cwd.statFile(io, local, .{}));
    try testing.expectError(error.FileNotFound, cwd.statFile(io, own, .{}));

    const project_layer = try files.read_layer(arena, io, cwd, local);
    try testing.expectEqualStrings("\"a/b\"", project_layer.values.get("model").?);
    try testing.expectEqualStrings("{\"X\":\"3\"}", project_layer.values.get("env").?);
    try testing.expectEqualStrings(
        "\"a/c\"",
        (try files.read_layer(arena, io, cwd, own)).values.get("model").?,
    );
    try testing.expectEqual(@as(i64, 0), try count_of(project_db, "SELECT count(*) FROM setting"));
    try testing.expectEqual(@as(i64, 0), try count_of(writer.db, "SELECT count(*) FROM setting"));

    try testing.expect(
        try files.write(
            arena,
            io,
            cwd,
            own,
            .session,
            &.{.{ .key = "model", .value = null }},
        ) == null,
    );
    try testing.expect((try files.read_layer(arena, io, cwd, own)).values.get("model") == null);
}

test "session: a missing file reads as a read failure and is not created" {
    var dir = try TestDir.init();
    defer dir.deinit();
    const path = try dir.db("s_none");
    defer testing.allocator.free(path);
    var result = try session.read_subscribe(
        testing.allocator,
        .{ .db_path = path, .session = "s_none", .project_id = "p" },
    );
    defer result.deinit(testing.allocator);
    try testing.expectEqual(session.Failure.read, result.failure);
}

// no reference test: the reference snapshot has no subagents member; a session with many large
// runs (1,335 runs, 15.5 MB in real use) must still open.
test "session: a snapshot keeps the newest subagents that fit in one message" {
    const gpa = testing.allocator;
    var dir = try TestDir.init();
    defer dir.deinit();
    const path = try dir.db("s_1");
    defer gpa.free(path);
    var writer = try session.Writer.open(gpa, testing.io, path, "s_1", T0);
    defer writer.close();
    const project_db = try paths.project_file(gpa, .native, dir.folder, .project_db);
    defer gpa.free(project_db);
    const project_db_z = try gpa.dupeSentinel(u8, project_db, 0);
    defer gpa.free(project_db_z);
    {
        var refusal: store.Refusal = .{};
        var db = try store.open(.project, project_db_z, .read_write, &refusal);
        defer db.close();
        const task = try gpa.alloc(u8, 8 << 10);
        defer gpa.free(task);
        @memset(task, 'x');
        try db.exec("BEGIN");
        // Running rows: the snapshot lists live subagents only.
        for (0..subagent_db.ROWS_MAX + 1) |n| {
            var id_buffer: [16]u8 = undefined;
            const run: Run = .{
                .id = try std.mem.print(&id_buffer, "yw_{d:0>6}", .{n}),
                .parent = "sup:s_1",
                .task = task,
                .state = .running,
                .created_ms = @intCast(n + 1),
            };
            try subagent_db.run_put(db, gpa, &run, "s_1", null);
        }
        try db.exec("COMMIT");
    }
    const reply_id_bytes = 8;
    var result = try session.read_subscribe(gpa, .{
        .db_path = path,
        .session = "s_1",
        .project_id = "p_1",
        .project_db_path = project_db_z,
        .reply_id_bytes = reply_id_bytes,
    });
    defer result.deinit(gpa);
    try testing.expectEqual(session.Failure.none, result.failure);
    try testing.expect(result.snapshot.len + reply_id_bytes + session.SNAPSHOT_REPLY_BYTES <=
        frame.MESSAGE_BYTES_MAX);
    // The newest run is kept; the oldest is cut.
    try testing.expect(std.mem.indexOf(u8, result.snapshot, "\"session\":\"yw_001024\"") != null);
    try testing.expect(std.mem.indexOf(u8, result.snapshot, "\"session\":\"yw_000000\"") == null);
    try testing.expect(std.mem.endsWith(u8, result.snapshot, "]}"));
}

fn append_items(writer: *session.Writer, count: u32) !void {
    var index: u32 = 0;
    while (index < count) : (index += 1) {
        var id_buffer: [16]u8 = undefined;
        const id = try std.mem.print(&id_buffer, "it_{d}", .{index + 1});
        const item: protocol.Item = .{
            .id = id,
            .kind = if ((index + 1) % 10 == 0) .user_message else .agent_message,
            .status = .completed,
            .at = "A",
            .data = .{ .json = "{}" },
        };
        var event = raw_event(.@"item.completed", "t_1", "{}");
        event.item = id;
        _ = try writer.append(T0, event, item);
    }
}

fn first_id(page: session.ItemsPage) []const u8 {
    const item = page.items[0];
    const start = std.mem.find(u8, item, "\"id\":\"").? + "\"id\":\"".len;
    const end = std.mem.findScalarPos(u8, item, start, '"').?;
    return item[start..end];
}

// no reference test: git grep -n 'session/items' a0301b53d -- src (the reference does not serve it)
test "session: items pages back from the snapshot cursor to the first item, by limit and kind" {
    var dir = try TestDir.init();
    defer dir.deinit();
    const path = try dir.db("s_1");
    defer testing.allocator.free(path);
    var writer = try session.Writer.open(testing.allocator, testing.io, path, "s_1", T0);
    defer writer.close();
    try append_items(&writer, 250);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // The newest page is the snapshot's items, and its next is the snapshot's cursor.
    var snapshot = try session.read_subscribe(
        testing.allocator,
        .{ .db_path = path, .session = "s_1", .project_id = "p_1" },
    );
    defer snapshot.deinit(testing.allocator);
    try testing.expect(std.mem.endsWith(u8, snapshot.snapshot, "\"history_cursor\":\"51\"}"));
    const newest = (try session.read_items(arena, writer.db, null, 200, &.{}, null)).?;
    try testing.expectEqual(200, newest.items.len);
    try testing.expectEqualStrings("it_51", first_id(newest));
    try testing.expectEqual(51, newest.next);

    // The page before the cursor ends at the first item: no next.
    const oldest = (try session.read_items(arena, writer.db, 51, 200, &.{}, null)).?;
    try testing.expectEqual(50, oldest.items.len);
    try testing.expectEqualStrings("it_1", first_id(oldest));
    try testing.expectEqualStrings(
        "{\"id\":\"it_50\",\"kind\":\"user_message\",\"status\":\"completed\"," ++
            "\"at\":\"A\",\"data\":{}}",
        oldest.items[49],
    );
    try testing.expectEqual(0, oldest.next);

    // A limit cuts the page at its newest items.
    const three = (try session.read_items(arena, writer.db, 51, 3, &.{}, null)).?;
    try testing.expectEqual(3, three.items.len);
    try testing.expectEqualStrings("it_48", first_id(three));
    try testing.expectEqual(48, three.next);

    // Kinds keep only the items of those kinds.
    const kinds = [_]protocol.ItemKind{.user_message};
    const users = (try session.read_items(arena, writer.db, null, 200, &kinds, null)).?;
    try testing.expectEqual(25, users.items.len);
    try testing.expectEqualStrings("it_10", first_id(users));
    try testing.expectEqual(0, users.next);

    // Before the first item: an empty page.
    const none = (try session.read_items(arena, writer.db, 1, 200, &.{}, null)).?;
    try testing.expectEqual(0, none.items.len);
    try testing.expectEqual(0, none.next);
}

test "session: an item keeps the place of its first event when a later event changes it" {
    var dir = try TestDir.init();
    defer dir.deinit();
    const path = try dir.db("s_1");
    defer testing.allocator.free(path);
    var writer = try session.Writer.open(testing.allocator, testing.io, path, "s_1", T0);
    defer writer.close();
    // A script starts, its call runs, then the script ends.
    for ([_][]const u8{ "script", "call", "script" }, 0..) |id, index| {
        const is_start = index == 0;
        var event = raw_event(
            if (is_start) .@"item.started" else .@"item.completed",
            "t_1",
            "{}",
        );
        event.item = id;
        _ = try writer.append(T0, event, protocol.Item{
            .id = id,
            .kind = .tool_call,
            .status = if (is_start) .running else .completed,
            .at = "A",
            .data = .{ .json = "{}" },
        });
    }
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const page = (try session.read_items(arena, writer.db, null, 200, &.{}, null)).?;
    try testing.expectEqual(2, page.items.len);
    try testing.expectEqualStrings("script", first_id(page));
    try testing.expect(std.mem.find(u8, page.items[0], "\"completed\"") != null);
}

test "session: read_subscribe waits out a brief exclusive lock on session.db" {
    var dir: TestDir = try .init();
    defer dir.deinit();
    const path = try dir.db("s_lock");
    defer testing.allocator.free(path);
    var writer = try session.Writer.open(testing.allocator, testing.io, path, "s_lock", T0);
    defer writer.close();

    // Hold an exclusive DB lock longer than READ_ONLY_BUSY_TIMEOUT_MS (50 ms).
    try writer.db.exec("PRAGMA locking_mode = EXCLUSIVE");
    try writer.db.exec("BEGIN EXCLUSIVE");
    try writer.db.exec("UPDATE meta SET title = 'locked'");
    const Holder = struct {
        db: *store.Db,
        fn release(self: *@This()) void {
            testing.io.sleep(.fromMilliseconds(150), .awake) catch |err| {
                std.log.warn("session lock sleep: {t}", .{err});
                return;
            };
            self.db.exec("COMMIT") catch |err|
                std.log.warn("session lock commit: {t}", .{err});
            self.db.exec("PRAGMA locking_mode = NORMAL") catch |err|
                std.log.warn("session lock mode: {t}", .{err});
            self.db.exec("SELECT 1 FROM meta LIMIT 1") catch |err|
                std.log.warn("session lock read: {t}", .{err});
        }
    };
    var holder: Holder = .{ .db = &writer.db };
    const thread = try std.Thread.spawn(.{}, Holder.release, .{&holder});
    defer thread.join();

    var result = try session.read_subscribe(
        testing.allocator,
        .{ .db_path = path, .session = "s_lock", .project_id = "p_1" },
    );
    defer result.deinit(testing.allocator);
    try testing.expectEqual(session.Failure.none, result.failure);
    try testing.expect(std.mem.find(u8, result.snapshot, "\"title\":\"locked\"") != null);
}

fn append_kind(
    writer: *session.Writer,
    id: []const u8,
    kind: protocol.ItemKind,
    data: []const u8,
) !void {
    const item: protocol.Item = .{
        .id = id,
        .kind = kind,
        .status = .completed,
        .at = "A",
        .data = .{ .json = data },
    };
    var event = raw_event(.@"item.completed", "t_1", "{}");
    event.item = id;
    _ = try writer.append(T0, event, item);
}

fn has_object(writer: *session.Writer, name: [:0]const u8) !bool {
    var statement = try writer.db.prepare("SELECT 1 FROM sqlite_schema WHERE name = ?");
    defer statement.finalize();
    try statement.bind_text(1, name);
    return statement.step();
}

test "session: a writer makes the snapshot indexes on an old file; a cut keeps skill rows" {
    var dir = try TestDir.init();
    defer dir.deinit();
    const path = try dir.db("s_1");
    defer testing.allocator.free(path);
    {
        var writer = try session.Writer.open(testing.allocator, testing.io, path, "s_1", T0);
        defer writer.close();
        try testing.expect(try has_object(&writer, "item_kind_seq"));
        try testing.expect(try has_object(&writer, "event_type_seq"));
        // A file of an older build: no index.
        try writer.db.exec("DROP INDEX item_kind_seq");
        try writer.db.exec("DROP INDEX event_type_seq");
    }
    var writer = try session.Writer.open(testing.allocator, testing.io, path, "s_1", T0);
    defer writer.close();
    try testing.expect(try has_object(&writer, "item_kind_seq"));
    try testing.expect(try has_object(&writer, "event_type_seq"));

    try append_kind(&writer, "m_1", .user_message,
        \\{"text":"<skill name=\"alpha\">body</skill>"}
    );
    try append_kind(&writer, "m_2", .@"x-ymir/custom",
        \\{"custom_type":"ymir-skill","details":{"name":"beta"}}
    );
    try append_kind(&writer, "m_3", .@"x-ymir/custom",
        \\{"custom_type":"ymir-skill-off","details":{"name":"alpha"}}
    );
    try append_kind(&writer, "m_4", .@"x-ymir/custom",
        \\{"custom_type":"ymir-skill-drop","details":{"names":["gamma"]}}
    );
    try append_kind(&writer, "m_5", .user_message,
        \\{"text":"no skill here"}
    );
    var index: u32 = 0;
    while (index < 201) : (index += 1) {
        var id_buffer: [16]u8 = undefined;
        const id = try std.mem.print(&id_buffer, "it_{d}", .{index + 1});
        try append_kind(&writer, id, .agent_message, "{}");
    }
    var result = try session.read_subscribe(
        testing.allocator,
        .{ .db_path = path, .session = "s_1", .project_id = "p_1" },
    );
    defer result.deinit(testing.allocator);
    try testing.expectEqual(session.Failure.none, result.failure);
    const skills = "\"x-ymir/skills\":[{\"name\":\"alpha\",\"off\":true,\"drop\":false}," ++
        "{\"name\":\"beta\",\"off\":false,\"drop\":false}," ++
        "{\"name\":\"gamma\",\"off\":true,\"drop\":true}]";
    try testing.expect(std.mem.find(u8, result.snapshot, skills) != null);
    try testing.expect(std.mem.endsWith(u8, result.snapshot, "\"history_cursor\":\"7\"}"));
}

/// Adds `count` items of `kind` before the last 200 messages of the history, each with `data`
/// and a pad of `pad_bytes` in it.
fn add_items(
    writer: *session.Writer,
    kind: protocol.ItemKind,
    count: u32,
    data: []const u8,
    pad_bytes: u32,
) !void {
    var insert = try writer.db.prepare("WITH RECURSIVE k(i) AS (SELECT 1 UNION ALL SELECT i + 1 " ++
        "FROM k WHERE i < ?1) INSERT INTO item (id, seq, kind, data) SELECT ?2 || i, 0, ?2, " ++
        "json_object('id', ?2 || i, 'data', json_set(?3, '$.pad', hex(zeroblob(?4 / 2)))) FROM k");
    defer insert.finalize();
    try insert.bind_int(1, count);
    try insert.bind_text(2, @tagName(kind));
    try insert.bind_text(3, data);
    try insert.bind_int(4, pad_bytes);
    try testing.expect(!try insert.step());
}

/// A file with a history that a snapshot cuts: 201 items after the one that loads `alpha`.
fn cut_history(writer: *session.Writer) !void {
    try append_kind(writer, "m_0", .user_message,
        \\{"text":"<skill name=\"alpha\">body</skill>"}
    );
    for (0..201) |index| {
        var id_buffer: [16]u8 = undefined;
        const id = try std.mem.print(&id_buffer, "it_{d}", .{index + 1});
        try append_kind(writer, id, .agent_message, "{}");
    }
}

const SkillBaseline = enum { known, absent };

/// Opens the history on a connection that fails when a statement reads a text of more than
/// `text_bytes_max`: the open must succeed, with or without the skill of `cut_history`.
fn expect_open(path: [:0]const u8, text_bytes_max: u31, skills: SkillBaseline) !void {
    var refusal: store.Refusal = .{};
    var db = try store.open(.session, path, .read_only, &refusal);
    defer db.close();
    db.limit_value_bytes(text_bytes_max);
    var result = try session.read_subscribe_on(
        testing.allocator,
        db,
        .{ .db_path = path, .session = "s_1", .project_id = "p_1" },
    );
    defer result.deinit(testing.allocator);
    try testing.expectEqual(session.Failure.none, result.failure);
    try testing.expect(std.mem.find(u8, result.snapshot, "\"id\":\"it_201\"") != null);
    try testing.expect(std.mem.find(u8, result.snapshot, "\"history_cursor\":") != null);
    const mark = std.mem.find(u8, result.snapshot, "\"x-ymir/skills\":[{\"name\":\"alpha\"");
    try testing.expectEqual(skills == .known, mark != null);
}

const LONG_TEXT_BYTES = 100_000;
const TEXT_READ_MAX = 60_000;
const LONG_TEXTS = 50;

test "session: the open of a long file with no skill index reads no long user message" {
    var dir = try TestDir.init();
    defer dir.deinit();
    const path = try dir.db("s_1");
    defer testing.allocator.free(path);
    var writer = try session.Writer.open(testing.allocator, testing.io, path, "s_1", T0);
    defer writer.close();
    try cut_history(&writer);
    try add_items(&writer, .user_message, LONG_TEXTS, "{\"text\":\"long\"}", LONG_TEXT_BYTES);
    try expect_open(path, TEXT_READ_MAX, .known);
    try writer.db.exec("DROP INDEX IF EXISTS item_skill_message");
    try expect_open(path, TEXT_READ_MAX, .absent);
}

test "session: the open reads no long skill message or custom item over the read limit" {
    const Kind = protocol.ItemKind;
    for ([_]Kind{ .user_message, .@"x-ymir/custom" }) |kind| {
        var dir = try TestDir.init();
        defer dir.deinit();
        const path = try dir.db("s_1");
        defer testing.allocator.free(path);
        var writer = try session.Writer.open(testing.allocator, testing.io, path, "s_1", T0);
        defer writer.close();
        try cut_history(&writer);
        try expect_open(path, TEXT_READ_MAX, .known);
        const data = if (kind == .user_message)
            "{\"text\":\"<skill name=\\\"beta\\\">\"}"
        else
            "{\"custom_type\":\"ymir-skill\",\"details\":{\"name\":\"beta\"}}";
        try add_items(&writer, kind, LONG_TEXTS, data, LONG_TEXT_BYTES);
        try expect_open(path, TEXT_READ_MAX, .absent);
    }
}

test "session: the skill baseline is absent over the item limit of a source" {
    var dir = try TestDir.init();
    defer dir.deinit();
    const path = try dir.db("s_1");
    defer testing.allocator.free(path);
    var writer = try session.Writer.open(testing.allocator, testing.io, path, "s_1", T0);
    defer writer.close();
    try cut_history(&writer);
    try writer.db.exec("DROP INDEX IF EXISTS item_skill_message");
    try add_items(&writer, .user_message, 255, "{\"text\":\"short\"}", 0);
    try add_items(&writer, .@"x-ymir/custom", 256, "{\"custom_type\":\"note\"}", 0);
    try expect_open(path, TEXT_READ_MAX, .known);
    try writer.db.exec("INSERT INTO item (id, seq, kind, data) " ++
        "VALUES ('one', 0, 'user_message', '{}')");
    try expect_open(path, TEXT_READ_MAX, .absent);
    try writer.db.exec("UPDATE item SET kind = 'x-ymir/custom' WHERE id = 'one'");
    try expect_open(path, TEXT_READ_MAX, .absent);
}

test "session: an index of another build under the skill index name does not fail the open" {
    var dir = try TestDir.init();
    defer dir.deinit();
    const path = try dir.db("s_1");
    defer testing.allocator.free(path);
    var writer = try session.Writer.open(testing.allocator, testing.io, path, "s_1", T0);
    defer writer.close();
    try cut_history(&writer);
    try writer.db.exec("DROP INDEX IF EXISTS item_skill_message; " ++
        "CREATE INDEX item_skill_message ON item (seq) WHERE kind = 'user_message' " ++
        "AND instr(data, '<skill name=') > 0");
    try expect_open(path, TEXT_READ_MAX, .known);
    try writer.db.exec("DROP INDEX item_kind_seq");
    try expect_open(path, TEXT_READ_MAX, .absent);
}

test "session: a writer makes the skill index only in a file of few items and few bytes" {
    const Size = enum { short, many_items, many_bytes };
    for (std.enums.values(Size)) |size| {
        var dir = try TestDir.init();
        defer dir.deinit();
        const path = try dir.db("s_1");
        defer testing.allocator.free(path);
        {
            var writer = try session.Writer.open(testing.allocator, testing.io, path, "s_1", T0);
            defer writer.close();
            try writer.db.exec("DROP INDEX IF EXISTS item_skill_message");
            switch (size) {
                .short => try add_items(&writer, .agent_message, 1000, "{}", 5000),
                .many_items => try add_items(&writer, .agent_message, 1001, "{}", 0),
                .many_bytes => try add_items(&writer, .user_message, 50, "{}", LONG_TEXT_BYTES),
            }
        }
        var writer = try session.Writer.open(testing.allocator, testing.io, path, "s_1", T0);
        defer writer.close();
        try testing.expectEqual(size == .short, try has_object(&writer, "item_skill_message"));
    }
}

/// The seq and `data` of each `subagent.updated` or `worker.updated` row, oldest first.
fn subagent_rows(gpa: std.mem.Allocator, db: session.Db) ![]const []const u8 {
    var statement = try db.prepare("SELECT seq, json_extract(data, '$.data.state') FROM event " ++
        "WHERE type IN ('subagent.updated', 'worker.updated') ORDER BY seq");
    defer statement.finalize();
    var rows: std.ArrayList([]const u8) = .empty;
    while (try statement.step()) {
        try rows.append(gpa, try gpa.print("{d} {s}", .{
            statement.column_int(0),
            statement.column_text(1),
        }));
    }
    return rows.items;
}

fn subagent_event(gpa: std.mem.Allocator, run: []const u8, state: []const u8) !protocol.Event {
    const data = try gpa.print("{{\"session\":\"{s}\",\"state\":\"{s}\",\"task\":\"brief\"}}", .{
        run, state,
    });
    return raw_event(.@"subagent.updated", null, data);
}

test "session: subagent.updated keeps one row per run; a replay gives each run's last state" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var dir = try TestDir.init();
    defer dir.deinit();
    const path = try dir.db("s_1");
    defer testing.allocator.free(path);
    var writer = try session.Writer.open(testing.allocator, testing.io, path, "s_1", T0);
    defer writer.close();
    _ = try writer.append(T0, raw_event(.@"turn.started", "t_1", "{\"id\":\"t_1\"}"), null);
    // N updates of one run leave 1 row with the last payload.
    for ([_][]const u8{ "queued", "running", "waiting", "done" }) |state| {
        _ = try writer.append(T0, try subagent_event(arena, "yw_a", state), null);
    }
    try testing.expectEqualDeep(@as([]const []const u8, &.{"5 done"}), try subagent_rows(
        arena,
        writer.db,
    ));
    // 2 runs leave 2 rows.
    _ = try writer.append(T0, try subagent_event(arena, "yw_b", "queued"), null);
    _ = try writer.append(T0, try subagent_event(arena, "yw_b", "running"), null);
    _ = try writer.append(T0, raw_event(.@"turn.completed", "t_1", "{}"), null);
    try testing.expectEqualDeep(
        @as([]const []const u8, &.{ "5 done", "7 running" }),
        try subagent_rows(arena, writer.db),
    );

    // A replay from seq 0 gives the latest state of each run, in seq order.
    var replay = try session.read_subscribe(testing.allocator, .{
        .db_path = path,
        .session = "s_1",
        .project_id = "p_1",
        .runner_ready = true,
        .after_seq = 0,
    });
    defer replay.deinit(testing.allocator);
    try testing.expectEqual(session.Failure.none, replay.failure);
    try testing.expectEqual(@as(i64, 8), replay.cursor);
    try testing.expect(!replay.more);
    const seqs = try arena.alloc(i64, replay.events.len);
    for (replay.events, seqs) |event, *seq| seq.* = event.seq;
    try testing.expectEqualSlices(i64, &.{ 1, 5, 7, 8 }, seqs);
    try testing.expect(std.mem.find(u8, replay.events[1].line, "\"state\":\"done\"") != null);
    try testing.expect(std.mem.find(u8, replay.events[2].line, "\"state\":\"running\"") != null);
    // The next event goes on after the last seq.
    try testing.expectEqual(
        @as(i64, 9),
        try writer.append(T0, try subagent_event(arena, "yw_a", "gone"), null),
    );
}

test "session: an open drops the subagent rows that a later row of the same run supersedes" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var dir = try TestDir.init();
    defer dir.deinit();
    const path = try dir.db("s_1");
    defer testing.allocator.free(path);
    {
        // Rows of an older server: every update of a run, and the old `worker.updated` name.
        var writer = try session.Writer.open(testing.allocator, testing.io, path, "s_1", T0);
        defer writer.close();
        try writer.db.exec("INSERT INTO event (seq, type, at, data) VALUES " ++
            "(1, 'worker.updated', 1, " ++
            "'{\"data\":{\"session\":\"yw_a\",\"state\":\"queued\"}}'), " ++
            "(2, 'subagent.updated', 1, " ++
            "'{\"data\":{\"session\":\"yw_a\",\"state\":\"running\"}}'), " ++
            "(3, 'turn.started', 1, '{}'), " ++
            "(4, 'subagent.updated', 1, " ++
            "'{\"data\":{\"session\":\"yw_b\",\"state\":\"queued\"}}'), " ++
            "(5, 'subagent.updated', 1, " ++
            "'{\"data\":{\"session\":\"yw_a\",\"state\":\"done\"}}'), " ++
            "(6, 'worker.updated', 1, '{\"data\":{\"session\":\"yw_c\",\"state\":\"done\"}}')");
    }
    var writer = try session.Writer.open(testing.allocator, testing.io, path, "s_1", T0);
    defer writer.close();
    try testing.expectEqualDeep(
        @as([]const []const u8, &.{ "4 queued", "5 done", "6 done" }),
        try subagent_rows(arena, writer.db),
    );
    try testing.expectEqual(
        @as(i64, 7),
        try writer.append(T0, raw_event(.@"turn.completed", "t_1", "{}"), null),
    );
}

const BURST_EVENTS = 100;

const BurstItem = struct { id: []const u8, kind: protocol.ItemKind };

/// Appends a burst of `BURST_EVENTS` events: a turn, tool items that start and complete, and
/// subagent updates that supersede each other.
fn append_burst(arena: std.mem.Allocator, writer: *session.Writer) !void {
    _ = try writer.append(T0, raw_event(.@"turn.started", "t_1", "{\"id\":\"t_1\"}"), null);
    for (1..BURST_EVENTS - 1) |index| {
        const item: BurstItem = .{
            .id = try arena.print("i_{d}", .{index / 3}),
            .kind = .tool_call,
        };
        switch (index % 3) {
            0 => _ = try writer.append(T0, try subagent_event(arena, "yw_a", "running"), null),
            1 => _ = try writer.append(T0, raw_event(.@"item.started", "t_1", "{}"), item),
            else => _ = try writer.append(T0, raw_event(.@"item.completed", "t_1", "{}"), item),
        }
    }
    _ = try writer.append(T0, raw_event(.@"turn.completed", "t_1", "{}"), null);
}

/// Each event row and each item row of `db` as one line, in seq order, then id order.
fn stored_rows(arena: std.mem.Allocator, db: session.Db) ![]const u8 {
    var text: std.ArrayList(u8) = .empty;
    var events = try db.prepare("SELECT seq, type, turn, item, author, at, data FROM event " ++
        "ORDER BY seq");
    defer events.finalize();
    while (try events.step()) {
        try text.print(arena, "{d} {s} {s} {s} {s} {d} {s}\n", .{
            events.column_int(0),  events.column_text(1), events.column_text(2),
            events.column_text(3), events.column_text(4), events.column_int(5),
            events.column_text(6),
        });
    }
    var items = try db.prepare("SELECT id, seq, kind, data FROM item ORDER BY id");
    defer items.finalize();
    while (try items.step()) {
        try text.print(arena, "{s} {d} {s} {s}\n", .{
            items.column_text(0), items.column_int(1), items.column_text(2), items.column_text(3),
        });
    }
    return text.items;
}

/// The table's last seq (0: no event).
fn top_seq(db: session.Db) !i64 {
    var statement = try db.prepare("SELECT COALESCE(MAX(seq), 0) FROM event");
    defer statement.finalize();
    try testing.expect(try statement.step());
    return statement.column_int(0);
}

fn replay_from_zero(path: [:0]const u8, id: []const u8) !session.SubscribeResult {
    return session.read_subscribe(testing.allocator, .{
        .db_path = path,
        .session = id,
        .project_id = "p_1",
        .runner_ready = true,
        .after_seq = 0,
    });
}

test "session batch: a burst in one batch stores the rows and replay of one commit per event" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var dir = try TestDir.init();
    defer dir.deinit();
    const single_path = try dir.db("s_1");
    defer testing.allocator.free(single_path);
    const batch_path = try dir.db("s_2");
    defer testing.allocator.free(batch_path);
    var single = try session.Writer.open(testing.allocator, testing.io, single_path, "s_1", T0);
    defer single.close();
    var batch = try session.Writer.open(testing.allocator, testing.io, batch_path, "s_2", T0);
    defer batch.close();

    const single_start = std.Io.Timestamp.now(testing.io, .awake);
    try append_burst(arena, &single);
    const single_ns = single_start.untilNow(testing.io, .awake).nanoseconds;

    const batch_start = std.Io.Timestamp.now(testing.io, .awake);
    try batch.begin_batch();
    try testing.expect(batch.batch_open());
    try append_burst(arena, &batch);
    // Before the commit, a reader sees no event of the batch.
    {
        var early = try replay_from_zero(batch_path, "s_2");
        defer early.deinit(testing.allocator);
        try testing.expectEqual(session.Failure.none, early.failure);
        try testing.expectEqual(@as(usize, 0), early.events.len);
    }
    try batch.commit_batch();
    const batch_ns = batch_start.untilNow(testing.io, .awake).nanoseconds;
    try testing.expect(!batch.batch_open());
    try testing.expect(!batch.db.in_transaction());

    try testing.expectEqual(single.last_seq, batch.last_seq);
    try testing.expectEqualStrings(
        try stored_rows(arena, single.db),
        try stored_rows(arena, batch.db),
    );
    var single_replay = try replay_from_zero(single_path, "s_1");
    defer single_replay.deinit(testing.allocator);
    var batch_replay = try replay_from_zero(batch_path, "s_2");
    defer batch_replay.deinit(testing.allocator);
    try testing.expect(single_replay.events.len > 0);
    try testing.expectEqual(single_replay.events.len, batch_replay.events.len);
    for (single_replay.events, batch_replay.events) |expected, actual| {
        try testing.expectEqual(expected.seq, actual.seq);
        try testing.expectEqualStrings(expected.line, actual.line);
    }
    try metric.line(
        "metric session append {d} events: one commit each {d:.3} ms, one batch {d:.3} ms",
        .{
            BURST_EVENTS,
            @as(f64, @floatFromInt(single_ns)) / 1e6,
            @as(f64, @floatFromInt(batch_ns)) / 1e6,
        },
    );
}

test "session batch: a rollback drops the batch; a failed append or commit leaves no open batch" {
    var dir = try TestDir.init();
    defer dir.deinit();
    const path = try dir.db("s_1");
    defer testing.allocator.free(path);
    var writer = try session.Writer.open(testing.allocator, testing.io, path, "s_1", T0);
    defer writer.close();
    try writer.db.exec("CREATE TABLE scratch (n INTEGER PRIMARY KEY)");
    try testing.expectEqual(
        @as(i64, 1),
        try writer.append(T0, raw_event(.@"turn.started", "t_1", "{}"), null),
    );

    // A rollback drops every append of the batch; the seq goes on after the last stored one.
    try writer.begin_batch();
    for (0..3) |_| _ = try writer.append(T0, raw_event(.@"turn.started", "t_1", "{}"), null);
    try testing.expectEqual(@as(i64, 4), writer.last_seq);
    writer.rollback_batch();
    try testing.expect(!writer.batch_open());
    try testing.expect(!writer.db.in_transaction());
    try testing.expectEqual(@as(i64, 1), writer.last_seq);
    try testing.expectEqual(@as(i64, 1), try top_seq(writer.db));
    try testing.expectEqual(
        @as(i64, 2),
        try writer.append(T0, raw_event(.@"turn.started", "t_1", "{}"), null),
    );

    // A failed append in a batch undoes only itself: the appends before and after it commit.
    try writer.begin_batch();
    try testing.expectEqual(
        @as(i64, 3),
        try writer.append(T0, raw_event(.@"turn.started", "t_1", "{}"), null),
    );
    try writer.db.exec("PRAGMA query_only = ON");
    try testing.expectError(
        error.Store,
        writer.append(T0, raw_event(.@"turn.started", "t_1", "{}"), null),
    );
    try writer.db.exec("PRAGMA query_only = OFF");
    try testing.expect(writer.db.in_transaction());
    try testing.expectEqual(
        @as(i64, 4),
        try writer.append(T0, raw_event(.@"turn.completed", "t_1", "{}"), null),
    );
    try writer.commit_batch();
    try testing.expectEqual(@as(i64, 4), try top_seq(writer.db));

    // A failed commit rolls the batch back, unlocks once, and the next append goes in.
    try writer.begin_batch();
    try testing.expectEqual(
        @as(i64, 5),
        try writer.append(T0, raw_event(.@"turn.started", "t_2", "{}"), null),
    );
    {
        var active = try writer.db.prepare("INSERT INTO scratch DEFAULT VALUES RETURNING n");
        defer active.finalize();
        try testing.expect(try active.step());
        try testing.expectError(error.Store, writer.commit_batch());
    }
    try testing.expect(!writer.batch_open());
    try testing.expect(!writer.db.in_transaction());
    try testing.expectEqual(@as(i64, 4), writer.last_seq);
    try testing.expectEqual(
        @as(i64, 5),
        try writer.append(T0, raw_event(.@"turn.started", "t_2", "{}"), null),
    );
    try testing.expectEqual(@as(i64, 5), try top_seq(writer.db));
}
