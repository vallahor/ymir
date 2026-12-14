const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const obs_query = @import("obs_query.zig");
const check_items = @import("../codemode/check_items.zig");
const file_query = @import("../scout/file_query.zig");

fn parse_json(arena: std.mem.Allocator, text: []const u8) !std.json.Value {
    const parsed = try std.json.parseFromSlice(std.json.Value, arena, text, .{});
    return parsed.value;
}

fn cell_str(row: obs_query.Row, key: []const u8) []const u8 {
    const v = row.get(key) orelse return "";
    return switch (v) {
        .string => |s| s,
        else => "",
    };
}

fn cell_int(row: obs_query.Row, key: []const u8) ?i64 {
    const v = row.get(key) orelse return null;
    return switch (v) {
        .int => |i| i,
        else => null,
    };
}

fn cell_bool(row: obs_query.Row, key: []const u8) ?bool {
    const v = row.get(key) orelse return null;
    return switch (v) {
        .boolean => |b| b,
        else => null,
    };
}

test "obs_query: table enum recognition" {
    try testing.expect(obs_query.is_obs_table("logs"));
    try testing.expect(obs_query.is_obs_table("procs"));
    try testing.expect(obs_query.is_obs_table("diagnostics"));
    try testing.expect(!obs_query.is_obs_table("metrics"));
    try testing.expect(!obs_query.is_obs_table(""));
    try testing.expectEqual(@as(usize, 3), obs_query.ObsTable.ALL_NAMES.len);
}

test "obs_query: logs parses JSONL and plain-text with levels and timestamps" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const log_data =
        "{\"ts\":\"2026-12-09T10:00:01Z\",\"level\":\"ERROR\",\"logger\":\"http\"," ++
        "\"code\":\"E_TIMEOUT\",\"msg\":\"request 42 timed out in 250ms\"}\n" ++
        "{\"timestamp\":\"2026-12-09T10:00:02Z\",\"severity\":\"WARNING\"," ++
        "\"component\":\"cache\",\"message\":\"evicted 128 keys\"}\n" ++
        "{\"at\":\"2026-12-09T10:00:03Z\",\"level\":50,\"msg\":\"numeric pino error 99\"}\n" ++
        "2026-12-09T10:00:04.123Z [INFO] server started on port 8080\n" ++
        "[10:00:05] FATAL: unrecoverable panic at 0xdeadbeef\n" ++
        "2026-12-09 10:00:06 level=debug " ++
        "trace_id=550e8400-e29b-41d4-a716-446655440000 ready\n" ++
        "plain unformatted line\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "app.log", .data = log_data });

    const req = try parse_json(arena,
        \\{"from":"logs","path":"app.log"}
    );
    const res = try obs_query.execute_json(
        io,
        arena,
        .{ .root_dir = tmp.dir },
        req,
        obs_query.DEFAULT_BOUNDS,
    );
    try testing.expect(!res.failed);
    try testing.expectEqual(@as(usize, 7), res.rows.len);
    try testing.expectEqual(@as(usize, 1), res.files_scanned);

    // Row 0: JSONL error
    try testing.expectEqualStrings("app.log", cell_str(res.rows[0], "path"));
    try testing.expectEqual(@as(?i64, 1), cell_int(res.rows[0], "line"));
    try testing.expectEqualStrings("error", cell_str(res.rows[0], "level"));
    try testing.expectEqualStrings("2026-12-09T10:00:01Z", cell_str(res.rows[0], "ts"));
    try testing.expectEqualStrings("request 42 timed out in 250ms", cell_str(res.rows[0], "msg"));
    try testing.expectEqualStrings(
        "request <N> timed out in <N>",
        cell_str(res.rows[0], "norm_msg"),
    );

    // Row 1: JSONL warning
    try testing.expectEqualStrings("warn", cell_str(res.rows[1], "level"));
    try testing.expectEqualStrings("evicted <N> keys", cell_str(res.rows[1], "norm_msg"));

    // Row 2: JSONL numeric pino level 50 -> error
    try testing.expectEqualStrings("error", cell_str(res.rows[2], "level"));

    // Row 3: Plain-text ISO + [INFO]
    try testing.expectEqualStrings("info", cell_str(res.rows[3], "level"));
    try testing.expectEqualStrings("2026-12-09T10:00:04.123Z", cell_str(res.rows[3], "ts"));
    try testing.expectEqualStrings("server started on port 8080", cell_str(res.rows[3], "msg"));

    // Row 4: Plain-text time-only + FATAL + hex
    try testing.expectEqualStrings("fatal", cell_str(res.rows[4], "level"));
    try testing.expectEqualStrings("10:00:05", cell_str(res.rows[4], "ts"));
    try testing.expectEqualStrings(
        "unrecoverable panic at <HEX>",
        cell_str(res.rows[4], "norm_msg"),
    );

    // Row 5: Plain-text level=debug + UUID
    try testing.expectEqualStrings("debug", cell_str(res.rows[5], "level"));
    try testing.expectEqualStrings("trace_id=<UUID> ready", cell_str(res.rows[5], "norm_msg"));

    // Row 6: Unknown level
    try testing.expectEqualStrings("unknown", cell_str(res.rows[6], "level"));
    try testing.expectEqualStrings("plain unformatted line", cell_str(res.rows[6], "msg"));
}

test "obs_query: logs norm_msg grouping aggregates repeated errors" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const log_data =
        \\2026-12-09T10:00:01Z ERROR failed to open "/var/log/run_1.log" pid=101 in 12ms
        \\2026-12-09T10:00:02Z ERROR failed to open "/var/log/run_2.log" pid=202 in 450ms
        \\2026-12-09T10:00:03Z ERROR failed to open "/var/log/run_3.log" pid=303 in 1.2s
        \\2026-12-09T10:00:04Z WARN retrying req 550e8400-e29b-41d4-a716-446655440000 at 0x10ab
        \\2026-12-09T10:00:05Z WARN retrying req 11111111-2222-3333-4444-555555555555 at 0x99ff
        \\2026-12-09T10:00:06Z INFO healthy
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "service.log", .data = log_data });

    const req = try parse_json(arena,
        \\{
        \\  "from": "logs",
        \\  "path": "service.log",
        \\  "where": {"level": {"in": ["error", "warn"]}},
        \\  "group": ["norm_msg"],
        \\  "agg": {"n": {"count": "*"}},
        \\  "order": ["-n"]
        \\}
    );
    const res = try obs_query.execute_json(
        io,
        arena,
        .{ .root_dir = tmp.dir },
        req,
        obs_query.DEFAULT_BOUNDS,
    );
    try testing.expect(!res.failed);
    try testing.expectEqual(@as(usize, 2), res.rows.len);

    try testing.expectEqualStrings(
        "failed to open <PATH> pid=<N> in <N>",
        cell_str(res.rows[0], "norm_msg"),
    );
    try testing.expectEqual(@as(?i64, 3), cell_int(res.rows[0], "n"));

    try testing.expectEqualStrings(
        "retrying req <UUID> at <HEX>",
        cell_str(res.rows[1], "norm_msg"),
    );
    try testing.expectEqual(@as(?i64, 2), cell_int(res.rows[1], "n"));
}

test "obs_query: logs masks secrets in JSONL and plain-text lines" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const secret_openai = "sk-proj1234567890abcdefghijklmnop";
    const secret_bearer =
        "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9." ++
        "eyJzdWIiOiIxMjM0NTY3ODkwIn0.abcdef1234567890";
    const secret_pass = "SuperSecretPass12345!";
    const log_data = try std.fmt.allocPrint(
        arena,
        "{{\"level\":\"ERROR\",\"msg\":\"auth failed key={s}\"}}\n" ++
            "2026-12-09T10:00:00Z WARN Authorization: Bearer {s}\n" ++
            "2026-12-09T10:00:01Z ERROR login password={s}\n",
        .{ secret_openai, secret_bearer, secret_pass },
    );
    try tmp.dir.writeFile(io, .{ .sub_path = "auth.log", .data = log_data });

    const req = try parse_json(arena,
        \\{"from":"logs","path":"auth.log"}
    );
    const res = try obs_query.execute_json(
        io,
        arena,
        .{ .root_dir = tmp.dir },
        req,
        obs_query.DEFAULT_BOUNDS,
    );
    try testing.expect(!res.failed);
    try testing.expectEqual(@as(usize, 3), res.rows.len);

    // None of the raw secrets may appear anywhere in TOON text or row fields.
    try testing.expect(std.mem.find(u8, res.text, secret_openai) == null);
    try testing.expect(std.mem.find(u8, res.text, secret_bearer) == null);
    try testing.expect(std.mem.find(u8, res.text, secret_pass) == null);
    try testing.expect(std.mem.find(u8, res.text, "[secret:") != null);

    for (res.rows) |row| {
        const msg = cell_str(row, "msg");
        const raw = cell_str(row, "raw");
        try testing.expect(std.mem.find(u8, msg, secret_openai) == null);
        try testing.expect(std.mem.find(u8, raw, secret_openai) == null);
        try testing.expect(std.mem.find(u8, msg, secret_bearer) == null);
        try testing.expect(std.mem.find(u8, raw, secret_bearer) == null);
        try testing.expect(std.mem.find(u8, msg, secret_pass) == null);
        try testing.expect(std.mem.find(u8, raw, secret_pass) == null);
    }
}

test "obs_query: logs enforces byte bounds, row bounds, and tail mode" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: std.ArrayList(u8) = .empty;
    for (1..21) |i| {
        try buf.print(arena, "2026-12-09T10:00:{d:0>2}Z INFO line number {d}\n", .{ i, i });
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "many.log", .data = buf.items });

    // Row bound
    var row_bounds = obs_query.DEFAULT_BOUNDS;
    row_bounds.rows_max = 5;
    const req_rows = try parse_json(arena,
        \\{"from":"logs","path":"many.log"}
    );
    const res_rows = try obs_query.execute_json(
        io,
        arena,
        .{ .root_dir = tmp.dir },
        req_rows,
        row_bounds,
    );
    try testing.expect(!res_rows.failed);
    try testing.expect(res_rows.truncated);
    try testing.expectEqual(@as(usize, 5), res_rows.rows.len);

    // Byte bound (prefix mode)
    var byte_bounds = obs_query.DEFAULT_BOUNDS;
    byte_bounds.file_bytes_max = 120;
    const res_bytes = try obs_query.execute_json(
        io,
        arena,
        .{ .root_dir = tmp.dir },
        req_rows,
        byte_bounds,
    );
    try testing.expect(!res_bytes.failed);
    try testing.expect(res_bytes.truncated);
    try testing.expect(res_bytes.rows.len > 0 and res_bytes.rows.len < 20);

    // Tail mode returns last 3 lines
    const req_tail = try parse_json(arena,
        \\{"from":"logs","path":"many.log","tail":3}
    );
    const res_tail = try obs_query.execute_json(
        io,
        arena,
        .{ .root_dir = tmp.dir },
        req_tail,
        obs_query.DEFAULT_BOUNDS,
    );
    try testing.expect(!res_tail.failed);
    try testing.expect(res_tail.truncated);
    try testing.expectEqual(@as(usize, 3), res_tail.rows.len);
    try testing.expectEqualStrings("line number 18", cell_str(res_tail.rows[0], "msg"));
    try testing.expectEqualStrings("line number 20", cell_str(res_tail.rows[2], "msg"));
}

test "obs_query: logs supports glob and explicit paths" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "logs");
    try tmp.dir.writeFile(io, .{ .sub_path = "logs/a.log", .data = "ERROR alpha\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "logs/b.log", .data = "WARN beta\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "logs/c.txt", .data = "INFO ignored\n" });

    const req_glob = try parse_json(arena,
        \\{"from":"logs","path":"logs/*.log"}
    );
    const res_glob = try obs_query.execute_json(
        io,
        arena,
        .{ .root_dir = tmp.dir },
        req_glob,
        obs_query.DEFAULT_BOUNDS,
    );
    try testing.expect(!res_glob.failed);
    try testing.expectEqual(@as(usize, 2), res_glob.files_scanned);
    try testing.expectEqual(@as(usize, 2), res_glob.rows.len);

    const req_paths = try parse_json(arena,
        \\{"from":"logs","paths":["logs/b.log"]}
    );
    const res_paths = try obs_query.execute_json(
        io,
        arena,
        .{ .root_dir = tmp.dir },
        req_paths,
        obs_query.DEFAULT_BOUNDS,
    );
    try testing.expect(!res_paths.failed);
    try testing.expectEqual(@as(usize, 1), res_paths.rows.len);
    try testing.expectEqualStrings("logs/b.log", cell_str(res_paths.rows[0], "path"));
}

const FakeProcs = struct {
    entries: []const obs_query.ProcEntry,

    fn list(
        ctx: ?*anyopaque,
        _: std.Io,
        _: std.mem.Allocator,
        max_rows: usize,
    ) std.mem.Allocator.Error![]const obs_query.ProcEntry {
        const self: *const FakeProcs = @ptrCast(@alignCast(ctx.?));
        return self.entries[0..@min(self.entries.len, max_rows)];
    }
};

test "obs_query: harness job rows show a pid only for a running job" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const running = obs_query.slot_entry(.running, 4242, 1, "zig build check");
    try testing.expectEqual(@as(?i64, 4242), running.pid);
    try testing.expectEqualStrings("zig", running.name);
    try testing.expectEqual(@as(?i64, null), obs_query.slot_entry(.running, 0, 2, "x").pid);
    const ended = obs_query.slot_entry(.ended, 4243, 3, "zig build");
    try testing.expectEqual(@as(?i64, null), ended.pid);
    try testing.expectEqualStrings("exited", ended.state);
    try testing.expectEqual(@as(?i64, null), obs_query.record_entry(4).pid);

    const entries = [_]obs_query.ProcEntry{ running, ended, obs_query.record_entry(4) };
    const ctx: obs_query.ObsContext = .{ .proc_entries = &entries };
    const req = try parse_json(
        arena,
        "{\"from\":\"procs\",\"select\":[\"job\",\"pid\",\"state\"]}",
    );
    const bounds = obs_query.DEFAULT_BOUNDS;
    const res = try obs_query.execute_json(testing.io, arena, ctx, req, bounds);
    try testing.expect(!res.failed);
    try testing.expect(std.mem.find(u8, res.text, ",0,") == null);
    try testing.expect(std.mem.find(u8, res.text, "1,4242,running") != null);

    // Rows from the harness name their scope in the summary line.
    const header = try file_query.render_toon_bounded(
        arena,
        "procs",
        &.{},
        &.{"job"},
        0,
        20,
        0,
        false,
        false,
        null,
        .{ .row_source = .harness_jobs },
    );
    try testing.expect(std.mem.startsWith(
        u8,
        header.text,
        "summary: 0 procs rows of the jobs of this session\n",
    ));
}

test "obs_query: procs match keeps the commands that hold one of its parts" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const entries = [_]obs_query.ProcEntry{
        .{ .pid = 11, .cmd = "zig build test", .job = 2, .elapsed_s = 3725 },
        .{ .pid = 12, .cmd = "sleep 30" },
        .{ .pid = 13, .cmd = "run-battery x", .elapsed_s = 90_061 },
    };
    const ctx: obs_query.ObsContext = .{ .proc_entries = &entries };
    const req = try parse_json(
        arena,
        "{\"from\":\"procs\",\"match\":\"zig|run-battery\"," ++
            "\"select\":[\"pid\",\"etime\",\"job\"]}",
    );
    const res = try obs_query.execute_json(testing.io, arena, ctx, req, obs_query.DEFAULT_BOUNDS);
    try testing.expect(!res.failed);
    try testing.expect(std.mem.find(u8, res.text, "11,\"01:02:05\",2") != null);
    try testing.expect(std.mem.find(u8, res.text, "13,\"1-01:01:01\",null") != null);
    try testing.expect(std.mem.find(u8, res.text, "12,") == null);
}

test "obs_query: procs takes rss_kb in where and order, also with no rows" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const entries = [_]obs_query.ProcEntry{
        .{ .pid = 11, .cmd = "zig build test", .rss_kb = 512 },
        .{ .pid = 12, .cmd = "sleep 30", .rss_kb = 64 },
        .{ .pid = 13, .cmd = "run-battery x", .rss_kb = 2048 },
    };
    const by_size = "{\"from\":\"procs\",\"where\":{\"rss_kb\":{\"gte\":512}}," ++
        "\"order\":[\"-rss_kb\"],\"select\":[\"pid\",\"rss_kb\"]}";
    const full = try obs_query.execute_json(
        testing.io,
        arena,
        .{ .proc_entries = &entries },
        try parse_json(arena, by_size),
        obs_query.DEFAULT_BOUNDS,
    );
    try testing.expect(!full.failed);
    try testing.expectEqual(2, full.rows.len);
    try testing.expectEqual(13, cell_int(full.rows[0], "pid"));
    try testing.expectEqual(11, cell_int(full.rows[1], "pid"));

    // A session with no job has no rows: the column is known all the same.
    const empty = try obs_query.execute_json(
        testing.io,
        arena,
        .{},
        try parse_json(arena, by_size),
        obs_query.DEFAULT_BOUNDS,
    );
    try testing.expect(!empty.failed);
    try testing.expectEqual(0, empty.rows.len);

    // The error of an unknown column names rss_kb with the other columns.
    const bad = try obs_query.execute_json(
        testing.io,
        arena,
        .{},
        try parse_json(arena, "{\"from\":\"procs\",\"order\":[\"nope\"]}"),
        obs_query.DEFAULT_BOUNDS,
    );
    try testing.expect(bad.failed);
    const valid = switch (bad.fault orelse return error.TestUnexpectedResult) {
        .unknown_column => |unknown| unknown.valid,
        else => return error.TestUnexpectedResult,
    };
    try testing.expectEqualStrings(
        "pid, ppid, pgid, state, etime, name, cmd, job, owned, rss_kb",
        try std.mem.join(arena, ", ", valid),
    );
}

test "obs_query: procs supports deterministic provider, where, select, group, order, limit, TOON" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;

    const fake_entries = [_]obs_query.ProcEntry{
        .{
            .pid = 1001,
            .ppid = 100,
            .pgid = 1001,
            .state = "running",
            .name = "zig",
            .cmd = "zig build test -Dfilter=obs_query",
            .job = 1,
            .owned = true,
        },
        .{
            .pid = 1002,
            .ppid = 100,
            .pgid = 1002,
            .state = "running",
            .name = "zig",
            .cmd = "zig build check",
            .job = 2,
            .owned = true,
        },
        .{
            .pid = 2001,
            .ppid = 1,
            .pgid = 2001,
            .state = "sleeping",
            .name = "postgres",
            .cmd = "/usr/bin/postgres -D /var/lib/pg",
            .job = null,
            .owned = false,
        },
    };
    const fake: FakeProcs = .{ .entries = &fake_entries };
    const ctx: obs_query.ObsContext = .{
        .proc_provider = .{ .ctx = @ptrCast(@constCast(&fake)), .list_fn = FakeProcs.list },
    };

    // Filter owned + contains + order + limit + select
    const req_filter = try parse_json(arena,
        \\{
        \\  "from": "procs",
        \\  "where": {"owned": true, "cmd": {"contains": "zig"}},
        \\  "select": ["pid", "name", "job", "owned"],
        \\  "order": ["-pid"],
        \\  "limit": 1
        \\}
    );
    const res_filter = try obs_query.execute_json(
        io,
        arena,
        ctx,
        req_filter,
        obs_query.DEFAULT_BOUNDS,
    );
    try testing.expect(!res_filter.failed);
    try testing.expectEqual(@as(usize, 2), res_filter.total);
    try testing.expectEqual(@as(usize, 1), res_filter.rows.len);
    try testing.expectEqual(@as(?i64, 1002), cell_int(res_filter.rows[0], "pid"));
    try testing.expectEqual(@as(?i64, 2), cell_int(res_filter.rows[0], "job"));
    try testing.expectEqual(@as(?bool, true), cell_bool(res_filter.rows[0], "owned"));
    try testing.expect(std.mem.find(u8, res_filter.text, "summary: 2 procs rows") != null);
    try testing.expect(std.mem.find(u8, res_filter.text, "rows[1]{pid,name,job,owned}:") != null);

    // Group by name
    const req_group = try parse_json(arena,
        \\{
        \\  "from": "procs",
        \\  "group": ["name"],
        \\  "agg": {"n": {"count": "*"}},
        \\  "order": ["-n"]
        \\}
    );
    const res_group = try obs_query.execute_json(
        io,
        arena,
        ctx,
        req_group,
        obs_query.DEFAULT_BOUNDS,
    );
    try testing.expect(!res_group.failed);
    try testing.expectEqual(@as(usize, 2), res_group.rows.len);
    try testing.expectEqualStrings("zig", cell_str(res_group.rows[0], "name"));
    try testing.expectEqual(@as(?i64, 2), cell_int(res_group.rows[0], "n"));
}

test "obs_query: diagnostics merges check items with severity ordering and grouping" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;

    const extra_diags = [_]obs_query.DiagItem{
        .{
            .source = .check,
            .path = "src/b.zig",
            .line = 12,
            .col = 4,
            .severity = .warning,
            .code = "unused_var",
            .message = "unused local variable",
        },
        .{
            .source = .check,
            .path = "src/a.zig",
            .line = 30,
            .col = 1,
            .severity = .@"error",
            .code = "type_mismatch",
            .message = "expected u32, found i32",
        },
    };
    const ck_items = [_]check_items.Item{
        .{
            .path = "src/a.zig",
            .line = 10,
            .col = 2,
            .severity = "error",
            .message = "undeclared identifier 'foo'",
            .source = "zig build check",
        },
        .{
            .path = "src/c.zig",
            .line = 5,
            .col = 1,
            .severity = "note",
            .message = "declared here",
            .source = "zig build check",
        },
    };
    const ctx: obs_query.ObsContext = .{
        .diagnostics = &extra_diags,
        .check_items = &ck_items,
    };

    // Default ordering: error first, then path, then line
    const req_all = try parse_json(arena,
        \\{"from":"diagnostics"}
    );
    const res_all = try obs_query.execute_json(
        io,
        arena,
        ctx,
        req_all,
        obs_query.DEFAULT_BOUNDS,
    );
    try testing.expect(!res_all.failed);
    try testing.expectEqual(@as(usize, 4), res_all.rows.len);
    // Row 0: src/a.zig:10 (check error)
    try testing.expectEqualStrings("error", cell_str(res_all.rows[0], "severity"));
    try testing.expectEqualStrings("check", cell_str(res_all.rows[0], "source"));
    try testing.expectEqualStrings("src/a.zig", cell_str(res_all.rows[0], "path"));
    try testing.expectEqual(@as(?i64, 10), cell_int(res_all.rows[0], "line"));
    // Row 1: src/a.zig:30 (check error)
    try testing.expectEqualStrings("error", cell_str(res_all.rows[1], "severity"));
    try testing.expectEqualStrings("check", cell_str(res_all.rows[1], "source"));
    try testing.expectEqual(@as(?i64, 30), cell_int(res_all.rows[1], "line"));
    // Row 2: src/b.zig:12 (check warning)
    try testing.expectEqualStrings("warning", cell_str(res_all.rows[2], "severity"));
    // Row 3: src/c.zig:5 (check info)
    try testing.expectEqualStrings("info", cell_str(res_all.rows[3], "severity"));

    // Filter where severity="error"
    const req_err = try parse_json(arena,
        \\{"from":"diagnostics","where":{"severity":"error"}}
    );
    const res_err = try obs_query.execute_json(
        io,
        arena,
        ctx,
        req_err,
        obs_query.DEFAULT_BOUNDS,
    );
    try testing.expect(!res_err.failed);
    try testing.expectEqual(@as(usize, 2), res_err.rows.len);

    // Group by path + TOON grouped output
    const req_grp = try parse_json(arena,
        \\{
        \\  "from": "diagnostics",
        \\  "group": ["path"],
        \\  "agg": {"n": {"count": "*"}},
        \\  "order": ["-n", "path"],
        \\  "grouped": true
        \\}
    );
    const res_grp = try obs_query.execute_json(
        io,
        arena,
        ctx,
        req_grp,
        obs_query.DEFAULT_BOUNDS,
    );
    try testing.expect(!res_grp.failed);
    try testing.expectEqual(@as(usize, 3), res_grp.rows.len);
    try testing.expectEqualStrings("src/a.zig", cell_str(res_grp.rows[0], "path"));
    try testing.expectEqual(@as(?i64, 2), cell_int(res_grp.rows[0], "n"));
    try testing.expect(std.mem.find(u8, res_grp.text, "src/a.zig") != null);
}

test "obs_query: error-as-prompt for unknown table and missing logs path" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;

    const req_unknown = try parse_json(arena,
        \\{"from":"unknown_table"}
    );
    const res_unknown = try obs_query.execute_json(
        io,
        arena,
        .{},
        req_unknown,
        obs_query.DEFAULT_BOUNDS,
    );
    try testing.expect(res_unknown.failed);
    try testing.expect(std.mem.find(u8, res_unknown.error_text, "unknown table") != null);
    const has_tables =
        std.mem.find(u8, res_unknown.error_text, "logs, procs, diagnostics") != null;
    try testing.expect(has_tables);

    const req_no_path = try parse_json(arena,
        \\{"from":"logs"}
    );
    const res_no_path = try obs_query.execute_json(
        io,
        arena,
        .{},
        req_no_path,
        obs_query.DEFAULT_BOUNDS,
    );
    try testing.expect(res_no_path.failed);
    try testing.expect(std.mem.find(u8, res_no_path.error_text, "requires \"path\"") != null);
}

test "query: obs and ymir errors keep the model's own args: obs unknown table" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const req = try parse_json(arena,
        \\{"from":"log","path":"build.log","limit":5}
    );
    const res = try obs_query.execute_json(testing.io, arena, .{}, req, obs_query.DEFAULT_BOUNDS);
    try testing.expect(res.failed);
    try testing.expectEqualStrings(
        "Error: obs_query: unknown table \"log\"; did you mean \"logs\"?\n" ++
            "Next step: query{from=\"logs\", path=\"build.log\", limit=5}",
        res.error_text,
    );
}

test "obs_query: logs recursive ** glob matches nested subdirectories" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "logs/sub");
    try tmp.dir.createDirPath(io, "logs/a/b");
    try tmp.dir.writeFile(io, .{
        .sub_path = "logs/sub/a.log",
        .data = "2026-12-09T10:00:00Z ERROR sub failure\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "logs/a/b/c.log",
        .data = "2026-12-09T10:01:00Z WARN deep warning\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "logs/sub/ignore.txt",
        .data = "2026-12-09T10:02:00Z ERROR should not match\n",
    });

    const req = try parse_json(arena,
        \\{"from": "logs", "path": "logs/**/*.log", "order": ["path"]}
    );
    const res = try obs_query.execute_json(
        io,
        arena,
        .{ .root_dir = tmp.dir },
        req,
        obs_query.DEFAULT_BOUNDS,
    );
    try testing.expect(!res.failed);
    try testing.expectEqual(@as(usize, 2), res.rows.len);
    try testing.expectEqualStrings("logs/a/b/c.log", cell_str(res.rows[0], "path"));
    try testing.expectEqualStrings("logs/sub/a.log", cell_str(res.rows[1], "path"));
}

test "obs_query: procs sets truncated when provider exceeds bounds.rows_max" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;

    const fake_entries = [_]obs_query.ProcEntry{
        .{
            .pid = 101,
            .ppid = 1,
            .pgid = 101,
            .state = "running",
            .name = "alpha",
            .cmd = "alpha --run",
            .job = 1,
            .owned = true,
        },
        .{
            .pid = 102,
            .ppid = 1,
            .pgid = 102,
            .state = "running",
            .name = "beta",
            .cmd = "beta --run",
            .job = 2,
            .owned = true,
        },
        .{
            .pid = 103,
            .ppid = 1,
            .pgid = 103,
            .state = "running",
            .name = "gamma",
            .cmd = "gamma --run",
            .job = 3,
            .owned = true,
        },
    };
    const fake: FakeProcs = .{ .entries = &fake_entries };
    const ctx: obs_query.ObsContext = .{
        .proc_provider = .{ .ctx = @ptrCast(@constCast(&fake)), .list_fn = FakeProcs.list },
    };

    var bounds = obs_query.DEFAULT_BOUNDS;
    bounds.rows_max = 2;

    const req = try parse_json(arena,
        \\{"from": "procs", "order": ["pid"]}
    );
    const res = try obs_query.execute_json(io, arena, ctx, req, bounds);
    try testing.expect(!res.failed);
    try testing.expect(res.truncated);
    try testing.expectEqual(@as(usize, 2), res.rows.len);
    try testing.expectEqual(@as(?i64, 101), cell_int(res.rows[0], "pid"));
    try testing.expectEqual(@as(?i64, 102), cell_int(res.rows[1], "pid"));
}

extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;

test "obs_query: logs glob with regular-file static prefix fails as not a directory" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "not a dir\n" });

    const req = try parse_json(arena,
        \\{"from": "logs", "path": "a.txt/*.log"}
    );
    const res = try obs_query.execute_json(
        io,
        arena,
        .{ .root_dir = tmp.dir },
        req,
        obs_query.DEFAULT_BOUNDS,
    );
    try testing.expect(res.failed);
    try testing.expectEqualStrings(
        "obs_query: log path is not a directory: \"a.txt/*.log\"",
        res.error_text,
    );
}

test "obs_query: logs refuses FIFO with unsupported file type error" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    var full_buf: [std.Io.Dir.max_path_bytes + 16]u8 = undefined;
    const full = try std.mem.print(&full_buf, "{s}/pipe.log", .{path_buf[0..dir_len]});
    const fifo = try std.posix.toPosixPath(full);
    try testing.expectEqual(@as(c_int, 0), mkfifo(&fifo, 0o600));

    const req = try parse_json(arena,
        \\{"from": "logs", "path": "pipe.log"}
    );
    const res = try obs_query.execute_json(
        io,
        arena,
        .{ .root_dir = tmp.dir },
        req,
        obs_query.DEFAULT_BOUNDS,
    );
    try testing.expect(res.failed);
    try testing.expectEqualStrings(
        "obs_query: log path is an unsupported file type: \"pipe.log\"",
        res.error_text,
    );
}

test "obs_query: logs reads symlink inside root to regular file" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{
        .sub_path = "real.log",
        .data = "2026-12-09T10:00:00Z ERROR via symlink\n",
    });
    try tmp.dir.symLink(io, "real.log", "link.log", .{});

    const req = try parse_json(arena,
        \\{"from": "logs", "path": "link.log"}
    );
    const res = try obs_query.execute_json(
        io,
        arena,
        .{ .root_dir = tmp.dir },
        req,
        obs_query.DEFAULT_BOUNDS,
    );
    try testing.expect(!res.failed);
    try testing.expectEqual(@as(usize, 1), res.files_scanned);
    try testing.expectEqual(@as(usize, 1), res.rows.len);
    try testing.expectEqualStrings("via symlink", cell_str(res.rows[0], "msg"));
}

test "obs_query: procs match single literal, empty match, and combined where" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const entries = [_]obs_query.ProcEntry{
        .{ .pid = 21, .cmd = "/usr/bin/zig build test", .owned = true, .job = 1 },
        .{ .pid = 22, .cmd = "/usr/bin/zig fmt", .owned = false },
        .{ .pid = 23, .cmd = "sleep 60", .owned = true, .job = 2 },
    };
    const ctx: obs_query.ObsContext = .{ .proc_entries = &entries };
    const single_req = try parse_json(
        arena,
        "{\"from\":\"procs\",\"match\":\"zig\",\"select\":[\"pid\",\"cmd\"]}",
    );
    const single = try obs_query.execute_json(
        testing.io,
        arena,
        ctx,
        single_req,
        obs_query.DEFAULT_BOUNDS,
    );
    try testing.expect(!single.failed);
    try testing.expectEqual(@as(usize, 2), single.rows.len);

    const combined = try obs_query.execute_json(
        testing.io,
        arena,
        ctx,
        try parse_json(
            arena,
            "{\"from\":\"procs\",\"match\":\"zig\",\"where\":{\"owned\":true}," ++
                "\"select\":[\"pid\"]}",
        ),
        obs_query.DEFAULT_BOUNDS,
    );
    try testing.expect(!combined.failed);
    try testing.expectEqual(@as(usize, 1), combined.rows.len);
    try testing.expectEqual(@as(i64, 21), combined.rows[0].get("pid").?.int);

    const all = try obs_query.execute_json(
        testing.io,
        arena,
        ctx,
        try parse_json(arena, "{\"from\":\"procs\",\"match\":\"\"}"),
        obs_query.DEFAULT_BOUNDS,
    );
    try testing.expect(!all.failed);
    try testing.expectEqual(@as(usize, 3), all.rows.len);

    const none = try obs_query.execute_json(
        testing.io,
        arena,
        ctx,
        try parse_json(arena, "{\"from\":\"procs\",\"match\":\"no-such-proc\"}"),
        obs_query.DEFAULT_BOUNDS,
    );
    try testing.expect(!none.failed);
    try testing.expectEqual(@as(usize, 0), none.rows.len);
}
