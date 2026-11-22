//! Tests of the session data module: writer lock, seq after reopen, stale turn, snapshot
//! shape, replay and the resync point of a 10k-item session.

const std = @import("std");
const testing = std.testing;
const session = @import("session.zig");
const store = @import("../store/store.zig");
const protocol = @import("../wire/protocol.zig");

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
    return .{ .session = "s_1", .turn = turn, .type = event_type, .at = "2026-01-02T03:05:00.000Z", .data = .{ .json = data } };
}

test "session: a second writer is refused while the first holds the lock" {
    var dir = try TestDir.init();
    defer dir.deinit();
    const path = try dir.db("s_1");
    defer testing.allocator.free(path);
    var first = try session.Writer.open(testing.allocator, testing.io, path, "s_1", T0);
    try testing.expectError(error.Busy, session.Writer.open(testing.allocator, testing.io, path, "s_1", T0));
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

test "session: seq goes on after a reopen; meta keeps its first created" {
    var dir = try TestDir.init();
    defer dir.deinit();
    const path = try dir.db("s_1");
    defer testing.allocator.free(path);
    {
        var writer = try session.Writer.open(testing.allocator, testing.io, path, "s_1", T0);
        defer writer.close();
        try testing.expectEqual(@as(i64, 0), writer.last_seq);
        try testing.expectEqual(@as(i64, 1), try writer.append(T0, raw_event(.@"turn.started", "t_1", "{}"), null));
        const item: protocol.Item = .{ .id = "it_1", .turn = "t_1", .kind = .user_message, .status = .completed, .at = "A", .data = .{ .json = "{\"text\":\"hi\"}" } };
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
    try testing.expectEqual(@as(i64, 3), try writer.append(T0, raw_event(.@"turn.completed", "t_1", "{}"), null));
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
    var event = try db.prepare("INSERT INTO event (seq, type, turn, item, author, at, data) VALUES (?1, ?2, ?3, ?4, '', ?5, " ++
        "json_object('seq', ?1, 'session', (SELECT id FROM meta), 'turn', ?3, 'item', ?4, 'type', ?2, " ++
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
        const turn = try std.fmt.bufPrint(&turn_buffer, "t_{d}", .{cycle + 1});
        const n = cycle * 4;
        buffer.clearRetainingCapacity();
        try buffer.writer.print("{{\"id\":\"{s}\",\"status\":\"running\",\"input_item\":\"it_{d}\"}}", .{ turn, n + 1 });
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
                    try w.print("{{\"tool\":\"read\",\"args\":{{\"path\":\"src/f{d}.odin\"}},\"output\":", .{cycle});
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
            const item_id = try std.fmt.bufPrint(&id_buffer, "it_{d}", .{n + 1 + kind_index});
            item_buffer.clearRetainingCapacity();
            try item_buffer.writer.print("{{\"id\":\"{s}\",\"turn\":\"{s}\",\"kind\":\"{s}\",\"status\":\"completed\",\"data\":{s}}}", .{ item_id, turn, kind, buffer.written() });
            item.reset();
            try item.bind_text(1, item_id);
            try item.bind_int(2, seq + 1);
            try item.bind_text(3, kind);
            try item.bind_text(4, item_buffer.written());
            _ = try item.step();
            try put_event(&event, &seq, "item.completed", turn, item_id, item_buffer.written());
        }
        try put_event(&event, &seq, "turn.completed", turn, "", "{\"status\":\"completed\",\"usage\":{\"input\":1000,\"output\":200,\"cache_read\":0,\"cache_write\":0,\"cost\":0.01}}");
    }
    try db.exec("COMMIT");
}

fn put_event(statement: anytype, seq: *i64, event_type: []const u8, turn: []const u8, item: []const u8, data: []const u8) !void {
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
        var result = try session.read_subscribe(testing.allocator, .{ .db_path = path, .session = "imp10k", .project_id = "p", .after_seq = case.after });
        defer result.deinit(testing.allocator);
        try testing.expectEqual(session.Failure.none, result.failure);
        try testing.expectEqual(@as(i64, 15000), result.last_seq);
        try testing.expectEqual(case.cursor, result.cursor);
        try testing.expectEqual(case.more, result.more);
        try testing.expectEqual(@as(usize, @intCast(case.cursor - case.after)), result.events.len);
        try testing.expectEqual(case.after + 1, result.events[0].seq);
        try testing.expect(std.mem.startsWith(u8, result.events[0].line, session.EVENT_PREFIX ++ "{\"seq\":"));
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

test "session: snapshot shape, cut, turn and queue only when running, read while a writer holds the file" {
    var dir = try TestDir.init();
    defer dir.deinit();
    const path = try dir.db("s_1");
    defer testing.allocator.free(path);
    var writer = try session.Writer.open(testing.allocator, testing.io, path, "s_1", T0);
    defer writer.close();

    {
        var result = try session.read_subscribe(testing.allocator, .{ .db_path = path, .session = "s_1", .project_id = "p_1" });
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
        const id = try std.fmt.bufPrint(&id_buffer, "it_{d}", .{index + 1});
        const item: protocol.Item = .{ .id = id, .kind = .agent_message, .status = .completed, .at = "A", .data = .{ .json = "{}" } };
        var event = raw_event(.@"item.completed", "t_1", "{}");
        event.item = id;
        _ = try writer.append(T0, event, item);
    }
    _ = try writer.append(T0, raw_event(.@"queue.updated", "t_1", "[{\"id\":\"q_1\"}]"), null);

    var running = try session.read_subscribe(testing.allocator, .{ .db_path = path, .session = "s_1", .project_id = "p_1", .runner_ready = true });
    defer running.deinit(testing.allocator);
    try testing.expectEqual(session.Failure.none, running.failure);
    try testing.expectEqual(@as(i64, 203), running.last_seq);
    const snapshot = running.snapshot;
    try testing.expect(std.mem.startsWith(u8, snapshot,
        \\{"snapshot_seq":203,"session":{"id":"s_1","project":"p_1","title":"","created_at":"2026-01-02T03:05:00.000Z","status":"running","settings_rev":0,"last_seq":203},"turn":{"id":"t_1"},"items":[{"id":"it_2",
    ));
    try testing.expect(std.mem.endsWith(u8, snapshot,
        \\{"id":"it_201","kind":"agent_message","status":"completed","at":"A","data":{}}],"queue":[{"id":"q_1"}],"history_cursor":"3"}
    ));
    try testing.expectEqual(@as(usize, 200), std.mem.count(u8, snapshot, "\"kind\":\"agent_message\""));

    var idle = try session.read_subscribe(testing.allocator, .{ .db_path = path, .session = "s_1", .project_id = "p_1", .runner_ready = false, .full = true });
    defer idle.deinit(testing.allocator);
    try testing.expect(std.mem.indexOf(u8, idle.snapshot, "\"status\":\"idle\"") != null);
    try testing.expect(std.mem.indexOf(u8, idle.snapshot, "\"queue\"") == null);
    try testing.expect(std.mem.indexOf(u8, idle.snapshot, "\"turn\"") == null);
    try testing.expect(std.mem.indexOf(u8, idle.snapshot, "history_cursor") == null);
    try testing.expectEqual(@as(usize, 201), std.mem.count(u8, idle.snapshot, "\"kind\":\"agent_message\""));

    // A cursor past the cutoff gets a snapshot; a cursor at it gets an empty replay.
    var past = try session.read_subscribe(testing.allocator, .{ .db_path = path, .session = "s_1", .project_id = "p_1", .after_seq = 900 });
    defer past.deinit(testing.allocator);
    try testing.expect(past.snapshot.len > 0);
    var at = try session.read_subscribe(testing.allocator, .{ .db_path = path, .session = "s_1", .project_id = "p_1", .after_seq = 203 });
    defer at.deinit(testing.allocator);
    try testing.expectEqual(session.Failure.none, at.failure);
    try testing.expectEqual(@as(usize, 0), at.events.len);
    try testing.expect(!at.more);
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

    var before = try session.read_subscribe(testing.allocator, .{ .db_path = path, .session = "s_1", .project_id = "p_1", .runner_ready = true });
    defer before.deinit(testing.allocator);
    try testing.expectEqual(session.Failure.none, before.failure);
    try testing.expectEqual(@as(i64, 2), before.cursor);
    try testing.expect(std.mem.find(u8, before.snapshot, "\"turn\"") == null);

    // The next turn starts after the snapshot: the client gets it as an event after its cursor.
    _ = try writer.append(T0, raw_event(.@"turn.started", "t_2", "{\"id\":\"t_2\"}"), null);
    var replay = try session.read_subscribe(testing.allocator, .{ .db_path = path, .session = "s_1", .project_id = "p_1", .runner_ready = true, .after_seq = before.cursor });
    defer replay.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), replay.events.len);
    try testing.expectEqual(@as(i64, 3), replay.events[0].seq);
    try testing.expect(std.mem.find(u8, replay.events[0].line, "\"type\":\"turn.started\"") != null);

    // A snapshot at or past that seq has the turn.
    var after = try session.read_subscribe(testing.allocator, .{ .db_path = path, .session = "s_1", .project_id = "p_1", .runner_ready = true });
    defer after.deinit(testing.allocator);
    try testing.expect(std.mem.find(u8, after.snapshot, "\"snapshot_seq\":3,") != null);
    try testing.expect(std.mem.find(u8, after.snapshot, "\"turn\":{\"id\":\"t_2\"}") != null);
}

test "session: a missing file reads as a read failure and is not created" {
    var dir = try TestDir.init();
    defer dir.deinit();
    const path = try dir.db("s_none");
    defer testing.allocator.free(path);
    var result = try session.read_subscribe(testing.allocator, .{ .db_path = path, .session = "s_none", .project_id = "p" });
    defer result.deinit(testing.allocator);
    try testing.expectEqual(session.Failure.read, result.failure);
}
