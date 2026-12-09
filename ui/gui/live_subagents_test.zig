//! The sidebar and the subagent tabs against a real host whose project.db holds many ended runs:
//! only the live runs of the session show, with no fixed cut of the run history.

const std = @import("std");
const builtin = @import("builtin");
const ymui = @import("ymui");
const ymir_app = @import("ymir_app");
const ymir_client = @import("ymir_client");
const state_db = @import("state_db");

const testing = std.testing;
const App = ymir_app.App;
const link = ymir_app.link;

const ENDED_RUNS = 1000;
const LIVE_RUNS = 3;

// no reference test: user decision 2026-12-04 (the sidebar and the tabs list the live runs only).
test "live subagents: 1000 ended runs and 3 live ones give 3 sidebar rows and 3 subagent tabs" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var fixture: ymir_client.fixture.Fixture = .{};
    defer fixture.stop(io);
    try fixture.start(gpa, io, &.{ "--text", "ok" });
    var memory: std.heap.ArenaAllocator = .init(gpa);
    defer memory.deinit();
    const arena = memory.allocator();
    var client: ymir_client.Client = try .init(gpa, io, .{
        .name = "live-subagents-test",
        .timeout_ms = ymir_client.fixture.TIMEOUT_MS,
    });
    defer client.deinit();
    try client.connect(fixture.host.?.socket_path());
    const hello = try client.handshake(arena);
    const project: link.Project = .{ .id = hello.host.?.projects[0].id };

    var app: App = .init(gpa);
    defer app.deinit();
    try link.load_sessions(&app, &client, arena, project);
    const ctx = try ymui.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: ymui.testing.Testing = .init(gpa, .pixels(.{ .width = 1400, .height = 900 }, 1));
    defer t.deinit();
    // `n` in the sidebar makes the session through the wire.
    _ = try t.settle(ctx, &app);
    try t.type_char('n');
    _ = try t.settle(ctx, &app);
    try link.perform(&app, &client, arena, project);
    const session = try arena.dupe(u8, app.current() orelse return error.SessionMissing);

    try put_runs(fixture.project(), session);
    try link.open(&app, &client, arena, session);
    try testing.expectEqual(LIVE_RUNS, app.subagent_count());
    _ = try t.settle(ctx, &app);

    // Sidebar: one subagent row per live run, drawn.
    var rows: u32 = 0;
    for (app.side.lines()) |item| switch (item.line) {
        .child => rows += 1,
        else => {},
    };
    try testing.expectEqual(LIVE_RUNS, rows);
    const owner = app.find_session(session) orelse return error.SessionMissing;
    var tag_buffer: [32]u8 = undefined;
    for (0..LIVE_RUNS + 1) |index| {
        const tag = try std.mem.print(&tag_buffer, "child_{d}_{d}", .{ owner, index });
        try testing.expectEqual(index < LIVE_RUNS, ctx.find_tag(tag) != null);
    }

    // Subagent tabs: each listed subagent opens and keeps its tab.
    for (0..app.subagent_count()) |index| {
        app.open_subagent(@intCast(index));
        const tab = app.active_subagent_tab() orelse return error.TabMissing;
        app.toggle_subagent_tab_pin(tab);
    }
    try testing.expectEqual(LIVE_RUNS, app.subagent_tab_count());
}

/// Writes `ENDED_RUNS` ended runs and `LIVE_RUNS` running ones of `session` into the host's
/// project.db; the live ones are the oldest. The host's scheduler does not hold these rows.
fn put_runs(project: []const u8, session: []const u8) !void {
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try std.mem.printSentinel(
        &path_buffer,
        "{s}/.ymir/local/project.db",
        .{project},
        0,
    );
    var refusal: state_db.Refusal = .{};
    var db = try state_db.open(.project, path, .read_write, &refusal);
    defer db.close();
    var statement = try db.prepare(
        \\INSERT INTO run (id, parent, state, created, ended, data, session)
        \\ VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)
    );
    defer statement.finalize();
    var parent_buffer: [64]u8 = undefined;
    const parent = try std.mem.print(&parent_buffer, "sup:{s}", .{session});
    try db.exec("BEGIN");
    for (0..LIVE_RUNS + ENDED_RUNS) |index| {
        const live = index < LIVE_RUNS;
        const created: i64 = 1_700_000_000_000 + @as(i64, @intCast(index)) * 1000;
        const ended: i64 = if (live) 0 else created + 500;
        const state = if (live) "running" else "done";
        var id_buffer: [32]u8 = undefined;
        const id = try std.mem.print(&id_buffer, "yw_{x:0>16}", .{index});
        var data_buffer: [256]u8 = undefined;
        const data = try std.mem.print(
            &data_buffer,
            "{{\"id\":\"{s}\",\"parent\":\"{s}\",\"state\":\"{s}\",\"created_ms\":{d}," ++
                "\"ended_ms\":{d},\"cleanup\":\"{s}\"}}",
            .{ id, parent, state, created, ended, if (live) "" else "done" },
        );
        statement.reset();
        try statement.bind_text(1, id);
        try statement.bind_text(2, parent);
        try statement.bind_text(3, state);
        try statement.bind_int(4, created);
        try statement.bind_int(5, ended);
        try statement.bind_text(6, data);
        try statement.bind_text(7, session);
        _ = try statement.step();
    }
    try db.exec("COMMIT");
}
