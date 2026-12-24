//! `ymir-server storage-cleanup DIR [--prune-tools [DAYS]]`: one bounded round that folds the
//! write-ahead logs of the ended runs and sessions of the project at DIR into their databases,
//! and optionally prunes oversized raw tool-call outputs older than DAYS.

const std = @import("std");
const Writer = std.Io.Writer;
const clock = @import("../clock.zig");
const gui_ops = @import("../host/gui_ops.zig");
const paths = @import("../platform/paths.zig");
const sqlite = @import("../store/sqlite.zig");
const store = @import("../store/store.zig");
const session_lock = @import("../session/lock.zig");
const fold = @import("../session/fold.zig");

const USAGE = "usage: ymir-server storage-cleanup DIR [--prune-tools [DAYS]]\n";
const DEFAULT_PRUNE_DAYS: u32 = 30;
const PRUNE_DATABASES_MAX: u32 = 512;

const Options = struct {
    dir: []const u8,
    prune_tools_days: ?u32 = null,
};

fn parse_args(args: []const []const u8, err: *Writer) Writer.Error!?Options {
    var dir: ?[]const u8 = null;
    var prune_days: ?u32 = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--prune-tools")) {
            if (i + 1 < args.len and args[i + 1].len > 0 and args[i + 1][0] != '-') {
                if (std.fmt.parseInt(u32, args[i + 1], 10)) |days| {
                    prune_days = days;
                    i += 1;
                    continue;
                } else |_| {}
            }
            prune_days = DEFAULT_PRUNE_DAYS;
            continue;
        }
        if (arg.len == 0 or arg[0] == '-' or dir != null) {
            try err.writeAll(USAGE);
            return null;
        }
        dir = arg;
    }
    const chosen_dir = dir orelse {
        try err.writeAll(USAGE);
        return null;
    };
    return .{ .dir = chosen_dir, .prune_tools_days = prune_days };
}

/// Exit 0: the round ended. 1: DIR is not a project, or a database failed. 2: usage.
pub fn run(
    init: std.process.Init,
    args: []const [:0]const u8,
    out: *Writer,
    err: *Writer,
) (std.mem.Allocator.Error || Writer.Error)!u8 {
    const arena = init.arena.allocator();
    const slice = try arena.alloc([]const u8, args.len);
    for (args, slice) |a, *dst| dst.* = a;
    const options = (try parse_args(slice, err)) orelse return 2;
    return cleanup(init.io, arena, init.gpa, options.dir, options.prune_tools_days, out, err);
}
fn cleanup(
    io: std.Io,
    arena: std.mem.Allocator,
    gpa: std.mem.Allocator,
    dir: []const u8,
    prune_tools_days: ?u32,
    out: *Writer,
    err: *Writer,
) (std.mem.Allocator.Error || Writer.Error)!u8 {
    const root = std.Io.Dir.cwd().realPathFileAlloc(io, dir, arena) catch |failure| {
        try err.print("ymir-server: cannot open {s}: {t}\n", .{ dir, failure });
        return 1;
    };
    const state = paths.project_file(arena, .native, root, .state) catch |failure| {
        try err.print("ymir-server: cannot use {s}: {t}\n", .{ dir, failure });
        return 1;
    };
    std.Io.Dir.cwd().access(io, state, .{}) catch |failure| {
        try err.print("ymir-server: {s} has no project state: {t}\n", .{ dir, failure });
        return 1;
    };
    var failed: u32 = 0;
    var left: u32 = 0;
    for ([_]store.Kind{ .run_session, .session }) |kind| {
        const result = gui_ops.reclaim_database_space(io, arena, kind, root, "", .{});
        try out.print(
            "{s}: {d} folded, {d} live, {d} busy, {d} failed, {d} left; " ++
                "{d} bytes came back\n",
            .{
                if (kind == .session) "sessions" else "runs",
                result.databases_compacted,
                result.databases_live,
                result.databases_busy,
                result.databases_failed,
                result.databases_left,
                result.reclaimed_bytes,
            },
        );
        failed += result.databases_failed;
        left += result.databases_left;
    }
    if (prune_tools_days) |days| {
        var sys_clock = clock.SystemClock.init(io);
        const now_ms = sys_clock.clock().wall_ms();
        const pruned = prune_project_tool_outputs(io, gpa, state, now_ms, days);
        try out.print(
            "pruned: {d} tool outputs across {d} databases ({d} live, {d} failed, {d} left); " ++
                "{d} bytes cleared, {d} bytes came back\n",
            .{
                pruned.rows_pruned,
                pruned.databases_pruned,
                pruned.databases_live,
                pruned.databases_failed,
                pruned.databases_left,
                pruned.bytes_cleared,
                pruned.reclaimed_bytes,
            },
        );
        failed += pruned.databases_failed;
        left += pruned.databases_left;
    }
    if (left > 0) try out.writeAll("Run the command again for the databases that are left.\n");
    return if (failed > 0) 1 else 0;
}

const ProjectPruneReport = struct {
    databases_pruned: u32 = 0,
    databases_live: u32 = 0,
    databases_failed: u32 = 0,
    databases_left: u32 = 0,
    rows_pruned: u32 = 0,
    bytes_cleared: u64 = 0,
    reclaimed_bytes: u64 = 0,
};

fn prune_project_tool_outputs(
    io: std.Io,
    gpa: std.mem.Allocator,
    state_dir: []const u8,
    now_ms: i64,
    max_age_days: u32,
) ProjectPruneReport {
    var report: ProjectPruneReport = .{};
    var seen: u32 = 0;
    var db_arena: std.heap.ArenaAllocator = .init(gpa);
    defer db_arena.deinit();
    for ([_][]const u8{ "runs", "sessions" }) |folder| {
        const folder_path = paths.join(gpa, .native, &.{ state_dir, folder }) catch {
            report.databases_failed += 1;
            continue;
        };
        defer gpa.free(folder_path);
        var dir = std.Io.Dir.cwd().openDir(io, folder_path, .{ .iterate = true }) catch continue;
        defer dir.close(io);
        var it = dir.iterate();
        while (it.next(io) catch null) |entry| {
            if (entry.kind != .directory) continue;
            _ = db_arena.reset(.{ .retain_with_limit = 64 * 1024 });
            const scratch = db_arena.allocator();
            const db_path = paths.join(
                scratch,
                .native,
                &.{ folder_path, entry.name, "session.db" },
            ) catch {
                report.databases_failed += 1;
                continue;
            };
            const db_path_z = scratch.dupeSentinel(u8, db_path, 0) catch {
                report.databases_failed += 1;
                continue;
            };
            std.Io.Dir.cwd().access(io, db_path, .{}) catch continue;
            if (seen >= PRUNE_DATABASES_MAX) {
                report.databases_left += 1;
                continue;
            }
            seen += 1;

            var writer_lock = session_lock.WriterLock.acquire(
                scratch,
                io,
                db_path_z,
            ) catch |lock_err| switch (lock_err) {
                error.Busy => {
                    report.databases_live += 1;
                    continue;
                },
                error.OutOfMemory => {
                    report.databases_failed += 1;
                    continue;
                },
            };
            defer writer_lock.release();

            const before = store.db_disk_bytes(io, scratch, db_path);
            if (before.main == 0) {
                report.databases_failed += 1;
                continue;
            }
            var db = sqlite.Db.open(db_path_z, .read_write) catch {
                report.databases_failed += 1;
                continue;
            };
            db.busy_timeout(fold.BUSY_WAIT_MS) catch {
                db.close();
                report.databases_failed += 1;
                continue;
            };
            const one = store.prune_old_tool_outputs(db, scratch, now_ms, .{
                .max_age_days = max_age_days,
            }) catch {
                db.close();
                report.databases_failed += 1;
                continue;
            };
            db.close();

            if (one.rows_pruned > 0) {
                const after = store.db_disk_bytes(io, scratch, db_path).total();
                report.databases_pruned += 1;
                report.rows_pruned +|= one.rows_pruned;
                report.bytes_cleared +|= one.bytes_cleared;
                report.reclaimed_bytes +|= before.total() -| after;
            }
        }
    }
    return report;
}

const testing = std.testing;

test "storage cleanup: the command folds ended runs and refuses a folder with no project" {
    var fixture: @import("../session/fold_test.zig").Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    var out: Writer.Allocating = .init(arena);
    var err: Writer.Allocating = .init(arena);
    try testing.expectEqual(
        @as(u8, 1),
        try cleanup(
            testing.io,
            arena,
            testing.allocator,
            fixture.root,
            null,
            &out.writer,
            &err.writer,
        ),
    );
    try testing.expectEqualStrings("", out.written());
    const path = try fixture.killed_run("r_1");
    const before = fixture.disk(path).total();
    try testing.expectEqual(
        @as(u8, 0),
        try cleanup(
            testing.io,
            arena,
            testing.allocator,
            fixture.root,
            null,
            &out.writer,
            &err.writer,
        ),
    );
    const text = try arena.print(
        "runs: 1 folded, 0 live, 0 busy, 0 failed, 0 left; {d} bytes came back\n" ++
            "sessions: 0 folded, 0 live, 0 busy, 0 failed, 0 left; 0 bytes came back\n",
        .{before - fixture.disk(path).total()},
    );
    try testing.expectEqualStrings(text, out.written());
}

test "storage cleanup: parse_args supports optional --prune-tools [DAYS]" {
    var err_buf: Writer.Allocating = .init(testing.allocator);
    defer err_buf.deinit();

    const basic = (try parse_args(&.{"/tmp/proj"}, &err_buf.writer)).?;
    try testing.expectEqualStrings("/tmp/proj", basic.dir);
    try testing.expectEqual(@as(?u32, null), basic.prune_tools_days);

    const default_days = (try parse_args(&.{ "/tmp/proj", "--prune-tools" }, &err_buf.writer)).?;
    try testing.expectEqual(@as(?u32, DEFAULT_PRUNE_DAYS), default_days.prune_tools_days);

    const custom_days = (try parse_args(
        &.{ "/tmp/proj", "--prune-tools", "14" },
        &err_buf.writer,
    )).?;
    try testing.expectEqual(@as(?u32, 14), custom_days.prune_tools_days);

    const before_dir = (try parse_args(&.{ "--prune-tools", "7", "/tmp/proj" }, &err_buf.writer)).?;
    try testing.expectEqualStrings("/tmp/proj", before_dir.dir);
    try testing.expectEqual(@as(?u32, 7), before_dir.prune_tools_days);

    try testing.expectEqual(
        @as(?Options, null),
        try parse_args(&.{"--prune-tools"}, &err_buf.writer),
    );
    try testing.expectEqual(
        @as(?Options, null),
        try parse_args(&.{ "/tmp/proj", "--bogus" }, &err_buf.writer),
    );
}

test "storage cleanup: --prune-tools prunes old tool_call payloads end-to-end" {
    var fixture: @import("../session/fold_test.zig").Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();

    const db_path = try fixture.killed_run("r_old");
    const db_path_z = try arena.dupeSentinel(u8, db_path, 0);
    {
        var db = try sqlite.Db.open(db_path_z, .read_write);
        defer db.close();
        try db.exec(
            "CREATE TABLE IF NOT EXISTS meta " ++
                "(k INTEGER PRIMARY KEY, id TEXT, created INTEGER);" ++
                "CREATE TABLE IF NOT EXISTS item " ++
                "(id TEXT PRIMARY KEY, seq INTEGER, kind TEXT, data TEXT);" ++
                "DROP TABLE IF EXISTS event;" ++
                "CREATE TABLE event (seq INTEGER PRIMARY KEY AUTOINCREMENT, " ++
                "type TEXT, turn TEXT, item TEXT, author TEXT, at INTEGER, data TEXT);",
        );
        try db.exec("INSERT INTO meta (k, id, created) VALUES (0, 'r_old', 1000)");
        const big_out = try arena.alloc(u8, 8192);
        @memset(big_out, 'Z');
        const item_json = try std.fmt.allocPrint(
            arena,
            "{{\"id\":\"t1\",\"kind\":\"tool_call\",\"status\":\"completed\"," ++
                "\"data\":{{\"tool\":\"bash\",\"args\":{{}},\"output\":\"{s}\"}}}}",
            .{big_out},
        );
        const event_json = try std.fmt.allocPrint(
            arena,
            "{{\"seq\":1,\"session\":\"r_old\",\"item\":\"t1\"," ++
                "\"type\":\"item.completed\",\"data\":{s}}}",
            .{item_json},
        );
        var ins_item = try db.prepare(
            "INSERT INTO item (id, seq, kind, data) VALUES ('t1', 1, 'tool_call', ?)",
        );
        defer ins_item.finalize();
        try ins_item.bind_text(1, item_json);
        _ = try ins_item.step();

        var ins_ev = try db.prepare(
            "INSERT INTO event (type, turn, item, author, at, data) " ++
                "VALUES ('item.completed', 'u1', 't1', 'assistant', 1000, ?)",
        );
        defer ins_ev.finalize();
        try ins_ev.bind_text(1, event_json);
        _ = try ins_ev.step();
    }

    var out: Writer.Allocating = .init(arena);
    var err: Writer.Allocating = .init(arena);
    try testing.expectEqual(
        @as(u8, 0),
        try cleanup(
            testing.io,
            arena,
            testing.allocator,
            fixture.root,
            30,
            &out.writer,
            &err.writer,
        ),
    );
    try testing.expect(
        std.mem.find(u8, out.written(), "pruned: 1 tool outputs across 1 databases") != null,
    );
}
