//! The app against a real host (`ymir_client.fixture`): `n` in the sidebar makes a session
//! through the wire, a scripted turn of the fake provider runs, and the timeline frame shows
//! the user message, the tool call and the agent's text with its code block.

const std = @import("std");
const builtin = @import("builtin");
const titan = @import("titan");
const ymir_client = @import("ymir_client");
const app_file = @import("../app.zig");
const link = @import("../services/link.zig");
const sidebar = @import("../layouts/sidebar/sidebar.zig");
const settle_open_in = @import("../services/link_test.zig").settle_open_in;
const state_file = @import("../state/state.zig");
const status_file = @import("../layouts/status/status.zig");

const wire = ymir_client.wire;
const testing = std.testing;
const Client = ymir_client.Client;
const Fixture = ymir_client.fixture.Fixture;
const Testing = titan.testing.Testing;
const Context = titan.Context;
const App = app_file.App;

const TIMEOUT_MS = ymir_client.fixture.TIMEOUT_MS;
/// The messages the test reads before it gives up on the turn's end.
const MESSAGES_MAX: u32 = 20_000;

/// The frame record must equal the golden file `testdata/NAME`.
fn expect_golden(comptime name: []const u8, actual: []const u8) !void {
    try std.testing.expectEqualStrings(@embedFile("../testdata/" ++ name), actual);
}

test "queue controls: a real host delivers the steer in this turn and queues the follow-up" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var fixture: Fixture = .{};
    defer fixture.stop(io);
    try fixture.start(gpa, io, &.{ "--text", "word ", "--deltas", "40", "--delay", "25" });
    var client: Client = try .init(gpa, io, .{ .name = "app-test", .timeout_ms = TIMEOUT_MS });
    defer client.deinit();
    var memory: std.heap.ArenaAllocator = .init(gpa);
    defer memory.deinit();
    const arena = memory.allocator();
    try client.connect(fixture.host.?.socket_path());
    const hello = try client.handshake(arena);
    const project: link.Project = .{ .id = hello.host.?.projects[0].id };
    var app: App = .init(gpa);
    defer app.deinit();
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var screen: Testing = .init(gpa, .pixels(.{ .width = 1400, .height = 900 }, 1));
    defer screen.deinit();
    app.intent = .create;
    try link.perform(&app, &client, arena, project);
    _ = try client.call(arena, .@"turn/start", .{
        .session = app.current().?,
        .input = .{ .text = "original" },
    });
    var turn: ?[]const u8 = null;
    var delivered = false;
    for (0..MESSAGES_MAX) |_| {
        const message = try client.next_message(arena);
        try testing.expect(try link.apply(&app, arena, message) != .resync);
        _ = try link.drain_async(&app, &client, arena, project);
        if (app.local_queue()) |q| if (q.due) {
            _ = try screen.settle(ctx, &app);
            try link.perform(&app, &client, arena, project);
        };
        if (message != .event) continue;
        const event = message.event;
        if (event.type == .@"turn.completed") break;
        if (event.type == .@"item.delta" and turn == null) {
            turn = try arena.dupe(u8, app.timeline.text(app.timeline.turn));
            app.focus = .composer;
            _ = try screen.settle(ctx, &app);
            for ([_][]const u8{ "follow-up", "boundary input" }, 0..) |text, i| {
                app.composer.set_text(text);
                try screen.press_key(.enter, .{ .super = i == 1 });
                _ = try screen.settle(ctx, &app);
                try link.perform(&app, &client, arena, project);
            }
        }
        if (event.type == .@"item.completed") {
            const row = app.timeline.row(app.timeline.find(event.item.?).?);
            if (row.kind != .user_message) continue;
            const body = row.body;
            try testing.expect(!std.mem.eql(u8, body, "follow-up"));
            if (std.mem.eql(u8, body, "boundary input")) {
                try testing.expectEqualStrings(turn.?, row.turn);
                delivered = true;
                break;
            }
        }
    }
    try testing.expect(delivered);
    try testing.expect(app.queue_update);
    try testing.expectEqual(@as(u32, 1), app.pending.count);
    try testing.expectEqual(ymir_client.wire.TurnMode.queue, app.pending.modes[0]);
    try testing.expectEqualStrings("follow-up", app.pending.text(0));
}

// The host gives its runners YMIR_STATE_DB (server/src/host/serve.zig state_db_entry), so the
// app's global settings write through a session lands in the state's settings.zon.
// no reference test: git grep -n YMIR_STATE_DB a0301b53d -- src/gui src/host (the reference app
// sets it in src/gui/app_context_settings.odin:22 and has no test of the write through a host)
test "app: a real host: a global settings write through a session lands in settings.zon" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var fixture: Fixture = .{};
    defer fixture.stop(io);
    try fixture.start(gpa, io, &.{ "--text", "ok" });
    var client: Client = try .init(gpa, io, .{ .name = "app-test", .timeout_ms = TIMEOUT_MS });
    defer client.deinit();
    var memory: std.heap.ArenaAllocator = .init(gpa);
    defer memory.deinit();
    const arena = memory.allocator();
    try client.connect(fixture.host.?.socket_path());
    const hello = try client.handshake(arena);
    const project: link.Project = .{ .id = hello.host.?.projects[0].id };
    var app: App = .init(gpa);
    defer app.deinit();
    app.intent = .create;
    try link.perform(&app, &client, arena, project);
    _ = try client.call(arena, .@"settings/write", .{
        .session = app.current().?,
        .scope = .global,
        .key = "thinking",
        .value = .{ .string = "high" },
    });
    const settings = try std.fs.path.join(arena, &.{ fixture.state_dir(), "settings.zon" });
    const text = try std.Io.Dir.cwd().readFileAlloc(io, settings, arena, .limited(64 * 1024));
    try testing.expectEqualStrings(".{\n    .thinking = \"high\",\n}\n", text);
}

// no reference test: `git grep -i 'real host' a0301b53d -- '*.odin'` finds no GUI frame test
test "app: a real host: n makes a session, a turn shows in the timeline" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var fixture: Fixture = .{};
    defer fixture.stop(io);
    try fixture.start(gpa, io, &.{ "--tool", "echo hi", "--text", "Done:\n```\nhi\n```" });

    var client: Client = try .init(gpa, io, .{ .name = "app-test", .timeout_ms = TIMEOUT_MS });
    defer client.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try client.connect(fixture.host.?.socket_path());
    const hello = try client.handshake(arena);
    const project: link.Project = .{ .id = hello.host.?.projects[0].id };

    var app: App = .init(gpa);
    defer app.deinit();
    try link.load_sessions(&app, &client, arena, project);
    try testing.expectEqual(0, app.session_count());

    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .cells(120, 16));
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    try t.type_char('n');
    _ = try t.settle(ctx, &app);
    try link.perform(&app, &client, arena, project);
    try testing.expectEqual(1, app.session_count());
    try testing.expect(app.is_current(0));
    const session = app.current().?;
    // A new session opens in the background; the frame after the catalog reply finishes it.
    while (client.catalog_wait_ms()) |wait| {
        if (wait == 0) break;
        if (try client.poll_message(arena)) |message| _ = try link.apply(&app, arena, message);
    }
    try link.perform(&app, &client, arena, project);
    try testing.expectEqual(null, app.open_details);

    // This test checks a direct tool row, not the default tool mode or OS sandbox.
    _ = try client.call(arena, .@"settings/write", .{
        .session = session,
        .scope = .session,
        .key = "tools_mode",
        .value = .{ .string = "all" },
    });
    try set_sandbox(&client, arena, session, .off);
    _ = try client.call(arena, .@"turn/start", .{ .session = session, .input = .{ .text = "hello" } });
    var ended = false;
    for (0..MESSAGES_MAX) |_| {
        const message = try client.next_message(arena);
        try testing.expect(try link.apply(&app, arena, message) != .resync);
        switch (message) {
            .event => |event| if (event.type == .@"turn.completed") {
                ended = true;
                break;
            },
            .request, .host_closing, .unknown => {},
        }
    }
    try testing.expect(ended);
    try testing.expectEqual(@as(?wire.TurnStatus, .completed), app.timeline.turn_status);

    // The host lists the session it made, idle after its turn.
    try link.load_sessions(&app, &client, arena, project);
    try testing.expectEqual(1, app.session_count());
    try testing.expectEqualStrings(session, app.session_id(0));
    try testing.expectEqual(wire.SessionStatus.idle, app.session_status(0));
    try testing.expect(app.is_current(0));

    // Restore the default access setting before checking the frame.
    try set_sandbox(&client, arena, session, .on);
    _ = try next_event(&app, &client, arena, .@"settings.updated");
    // The host stamps each item with the wall clock in seconds, so the turn fold's duration
    // (src/agent/fold.odin:107) would change from run to run: the golden has none.
    for (app.timeline.rows.items(.at_s)) |*at_s| at_s.* = null;
    // A narrow frame: the timeline takes the whole width, and its frame has no random id.
    // The new width lays out every row again, with the folds.
    t.frame_metrics = .cells(80, 16);
    _ = try t.settle(ctx, &app);
    try expect_golden("host_timeline_cells.txt", t.recorded());
}

// no reference test: git grep -n 'Start worktree' a0301b53d -- src/gui src/i18n finds none;
// lesson 128: Start chat makes the session, then the prompt shows and takes the keys.
test "app: a real host: the prompt takes keys after a click, after a send and after a new session" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var fixture: Fixture = .{};
    defer fixture.stop(io);
    try fixture.start(gpa, io, &.{ "--text", "ok" });
    {
        var dir = try std.Io.Dir.cwd().openDir(io, fixture.project(), .{});
        defer dir.close(io);
        try dir.writeFile(io, .{ .sub_path = "a.zig", .data = "const a = 1;\n" });
        try dir.writeFile(io, .{ .sub_path = "b.swift", .data = "let a = 1\n" });
    }
    {
        // The census counts the tracked files only (`git ls-files`): add both to the index.
        const run = try ymir_client.fixture.safe_root.run_isolated(gpa, io, .{
            .root = fixture.root(),
            .home = fixture.root(),
            .tmp = fixture.root(),
            .state_dir = fixture.state_dir(),
            .project = fixture.project(),
            .extra_env = &.{.{ .name = "GIT_CONFIG_NOSYSTEM", .value = "1" }},
        }, .{
            .argv = &.{ "/usr/bin/git", "add", "a.zig", "b.swift" },
            .cwd = .{ .path = fixture.project() },
            .timeout = ymir_client.discover.timeout_of(io, TIMEOUT_MS),
        });
        defer gpa.free(run.stdout);
        defer gpa.free(run.stderr);
        try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, run.term);
    }

    var client: Client = try .init(gpa, io, .{ .name = "app-test", .timeout_ms = TIMEOUT_MS });
    defer client.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try client.connect(fixture.host.?.socket_path());
    const hello = try client.handshake(arena);
    const project: link.Project = .{ .id = hello.host.?.projects[0].id };

    var app: App = .init(gpa);
    defer app.deinit();
    try link.load_sessions(&app, &client, arena, project);
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1200, .height = 600 }, 1));
    defer t.deinit();
    _ = try t.settle(ctx, &app);

    // No prompt before a session: Start chat makes one.
    try testing.expect(ctx.find_tag("prompt") == null);
    try t.click_tag(ctx, "start_chat");
    _ = try t.settle(ctx, &app);
    try link.perform(&app, &client, arena, project);
    _ = try t.settle(ctx, &app);
    try testing.expect(app.current() != null);

    // A click on the prompt gives it the keys.
    try t.click_tag(ctx, "prompt");
    try t.write_text("oi");
    _ = try t.settle(ctx, &app);
    try testing.expectEqualStrings("oi", app.composer.text());

    // Enter sends. The prompt keeps the keys.
    try t.press_key(.enter, .{});
    _ = try t.settle(ctx, &app);
    try link.perform(&app, &client, arena, project);
    _ = try t.settle(ctx, &app);
    try link.perform(&app, &client, arena, project);
    _ = try t.settle(ctx, &app);
    var tries: usize = 0;
    while ((client.has_async(.grammars_status) or client.has_async(.grammar_offer_read)) and
        tries < 400) : (tries += 1)
    {
        _ = try link.drain_async(&app, &client, arena, project);
        if (client.has_async(.grammars_status) or client.has_async(.grammar_offer_read)) {
            try io.sleep(.fromMilliseconds(10), .awake);
        }
    }
    _ = try t.settle(ctx, &app);
    // The project's missing grammars show a notice; the prompt keeps the keys.
    try testing.expect(app.grammars.notice());
    try testing.expect(app.current() != null);
    try testing.expectEqualStrings("", app.composer.text());
    try t.write_text("next");
    _ = try t.settle(ctx, &app);
    try testing.expectEqualStrings("next", app.composer.text());

    // The turn's reply fills the timeline; a click on the prompt keeps the keys there.
    var ended = false;
    for (0..MESSAGES_MAX) |_| {
        const message = try client.next_message(arena);
        _ = try link.apply(&app, arena, message);
        switch (message) {
            .event => |event| if (event.type == .@"turn.completed") {
                ended = true;
                break;
            },
            .request, .host_closing, .unknown => {},
        }
    }
    try testing.expect(ended);
    _ = try t.settle(ctx, &app);
    try t.click_tag(ctx, "prompt");
    try t.write_text("!");
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(app_file.Pane.composer, app.focus);
    try testing.expectEqualStrings("next!", app.composer.text());
}

test "app: a real host keeps the grammar card's never for the project" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var fixture: Fixture = .{};
    defer fixture.stop(io);
    try fixture.start(gpa, io, &.{ "--text", "ok" });

    var client: Client = try .init(gpa, io, .{ .name = "app-test", .timeout_ms = TIMEOUT_MS });
    defer client.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try client.connect(fixture.host.?.socket_path());
    const hello = try client.handshake(arena);
    const project = hello.host.?.projects[0].id;
    const created = try client.call(arena, .@"session/create", .{ .project = project });
    const session = created.session.id;
    const keys = [_][]const u8{link.GRAMMAR_OFFER_KEY};
    const before =
        try client.call(arena, .@"settings/read", .{ .session = session, .keys = &keys });
    try testing.expect(!link.offer_never(before.settings));

    _ = client.call(arena, .@"settings/write", link.never_params(session)) catch |err| {
        std.debug.print("settings/write: {s}\n", .{client.last_error.message()});
        return err;
    };
    const after = try client.call(arena, .@"settings/read", .{ .session = session, .keys = &keys });
    try testing.expect(link.offer_never(after.settings));
}

test "app: settings/schema of a real host has every key of the status settings, with its type" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var fixture: Fixture = .{};
    defer fixture.stop(io);
    try fixture.start(gpa, io, &.{ "--text", "ok" });

    var client: Client = try .init(gpa, io, .{ .name = "app-test", .timeout_ms = TIMEOUT_MS });
    defer client.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try client.connect(fixture.host.?.socket_path());
    const hello = try client.handshake(arena);
    const project = hello.host.?.projects[0].id;
    const created = try client.call(arena, .@"session/create", .{ .project = project });
    const schema = try client.call(arena, .@"settings/schema", .{ .session = created.session.id });

    for (status_file.SETTINGS) |setting| {
        var found: ?wire.SettingSchema = null;
        for (schema.settings) |entry| {
            if (std.mem.eql(u8, entry.key, setting.key)) found = entry;
        }
        const entry = found orelse {
            std.debug.print("settings/schema has no key {s}\n", .{setting.key});
            return error.TestUnexpectedResult;
        };
        const wanted: wire.SettingType = switch (setting.type) {
            .string => .string,
            .boolean => .boolean,
        };
        try testing.expectEqual(wanted, entry.type);
        const layer: wire.SettingLayer = switch (setting.scope) {
            .session => .session,
            .project => .project,
            .global => .global,
        };
        try testing.expect(std.mem.findScalar(wire.SettingLayer, entry.scopes, layer) != null);
    }
}

test "app: a real host: two clients for two folders; the second folder is registered by its root" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var fixture: Fixture = .{};
    defer fixture.stop(io);
    try fixture.start(gpa, io, &.{ "--text", "ok" });
    var path_buffer: [256]u8 = undefined;
    const other_folder = try std.mem.print(&path_buffer, "{s}/q", .{fixture.root()});
    try ymir_client.fixture.init_project(gpa, io, fixture.root(), other_folder);
    var folder_buffer: [256]u8 = undefined;
    const other = try ymir_client.discover.real_folder(io, other_folder, &folder_buffer);

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var first: Client = try .init(gpa, io, .{ .name = "app-test-p", .timeout_ms = TIMEOUT_MS });
    defer first.deinit();
    try first.connect(fixture.host.?.socket_path());
    const first_hello = try first.handshake(arena);
    try testing.expectEqual(1, first_hello.host.?.projects.len);
    const first_projects = first_hello.host.?.projects;
    try testing.expect(ymir_client.discover.project_of(io, first_projects, other) == null);
    const first_project: link.Project = .{ .id = first_hello.host.?.projects[0].id };

    var second: Client = try .init(gpa, io, .{ .name = "app-test-q", .timeout_ms = TIMEOUT_MS });
    defer second.deinit();
    try second.connect(fixture.host.?.socket_path());
    _ = try second.handshake(arena);
    const second_project: link.Project = .{ .root = other };
    var app: App = .init(gpa);
    defer app.deinit();
    try link.start_sessions(&app, &second, arena, second_project);
    try testing.expectEqualStrings("", app.composer.notice());
    try testing.expectEqual(0, app.session_count());
    app.intent = .create;
    try link.perform(&app, &second, arena, second_project);
    try testing.expectEqualStrings("", app.composer.notice());
    try testing.expectEqual(1, app.session_count());
    try testing.expect(app.is_current(0));
    const session = try arena.dupe(u8, app.current().?);
    try link.load_sessions(&app, &second, arena, second_project);
    try testing.expectEqual(1, app.session_count());

    // The first folder's list does not have the session of the second folder.
    var first_app: App = .init(gpa);
    defer first_app.deinit();
    try link.start_sessions(&first_app, &first, arena, first_project);
    try testing.expectEqual(0, first_app.session_count());

    // A later client finds the second folder in the host's projects, with the session.
    var third: Client = try .init(gpa, io, .{ .name = "app-test-r", .timeout_ms = TIMEOUT_MS });
    defer third.deinit();
    try third.connect(fixture.host.?.socket_path());
    const third_hello = try third.handshake(arena);
    const found = ymir_client.discover.project_of(io, third_hello.host.?.projects, other) orelse
        return error.TestUnexpectedResult;
    var third_app: App = .init(gpa);
    defer third_app.deinit();
    try link.start_sessions(&third_app, &third, arena, .{ .id = found.id });
    try testing.expectEqual(1, third_app.session_count());
    try testing.expectEqualStrings(session, third_app.session_id(0));

    // The chooser shows the exact folder's sessions on the start view (lesson 134 replaces the
    // reference's open of the newest one); the user opens one of them.
    // reference: src/gui/app_palette_test.odin:8–14 (the host supplies the exact folder's list)
    try testing.expect(!link.open_folder(&first_app, &first, arena, null));
    try testing.expect(first_app.current() == null);
    try testing.expect(link.open_folder(&first_app, &first, arena, other));
    try testing.expectEqualStrings(other, first_app.project_root());
    try testing.expect(first_app.current() == null);
    try testing.expectEqual(1, first_app.session_count());
    try testing.expectEqualStrings(session, first_app.session_id(0));
    first_app.intent = .{ .open = 0 };
    try link.perform(&first_app, &first, arena, .{ .root = other });
    try settle_open_in(&first_app, &first, arena, .{ .root = other });
    try testing.expectEqualStrings(session, first_app.current() orelse return error.NoSession);

    // A folder open with a session open also shows the start view: the session is left, and
    // no session is made for the folder (lesson 134).
    var root_buffer: [256]u8 = undefined;
    const root = try ymir_client.discover.real_folder(io, fixture.root(), &root_buffer);
    try testing.expect(link.open_folder(&first_app, &first, arena, root));
    try testing.expectEqualStrings("", first_app.composer.notice());
    try testing.expectEqualStrings(root, first_app.project_root());
    try testing.expect(first_app.current() == null);
    // The first folder's group keeps its session; the new folder's group lists none
    // (src/gui/app_project_list.odin:17-31: the sidebar lists every opened project).
    try testing.expectEqual(1, first_app.session_count());
    try testing.expectEqualStrings(session, first_app.session_id(0));
    try testing.expect(first_app.sessions.items[0].project != sidebar.current_project(&first_app));
}

// reference: src/gui/app_project_list.odin:17-31 (the sidebar lists the launch dir and every
// project of state.projects) and src/state/state.odin:950-954 (Cmd+O lists the folder on top)
test "app: a real host: an opened folder joins the sidebar and the launch project stays" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var fixture: Fixture = .{};
    defer fixture.stop(io);
    try fixture.start(gpa, io, &.{ "--text", "ok" });
    var path_buffer: [256]u8 = undefined;
    const other_folder = try std.mem.print(&path_buffer, "{s}/q", .{fixture.root()});
    try ymir_client.fixture.init_project(gpa, io, fixture.root(), other_folder);
    var folder_buffer: [256]u8 = undefined;
    const other = try ymir_client.discover.real_folder(io, other_folder, &folder_buffer);

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var client: Client = try .init(gpa, io, .{ .name = "app-test-g", .timeout_ms = TIMEOUT_MS });
    defer client.deinit();
    try client.connect(fixture.host.?.socket_path());
    const hello = try client.handshake(arena);
    const launch: link.Project = .{ .id = hello.host.?.projects[0].id };
    const root = hello.host.?.projects[0].root;
    var app: App = .init(gpa);
    defer app.deinit();
    app.set_project_root(root);
    app.set_project(std.fs.path.basename(root));
    try link.start_sessions(&app, &client, arena, launch);
    app.intent = .create;
    try link.perform(&app, &client, arena, launch);
    try testing.expectEqual(1, app.session_count());
    const first = try arena.dupe(u8, app.current().?);

    // The launch project keeps its session when the other folder opens.
    try testing.expect(link.open_folder(&app, &client, arena, other));
    try testing.expectEqualStrings(other, app.project_root());
    try testing.expectEqual(1, app.session_count());
    app.intent = .create;
    try link.perform(&app, &client, arena, .{ .root = other });
    try testing.expectEqualStrings("", app.composer.notice());
    try testing.expectEqual(2, app.session_count());
    const second = try arena.dupe(u8, app.current().?);

    // Two groups: the opened folder on top, each with its own session.
    sidebar.plan(&app);
    var trace: std.ArrayList(u8) = .empty;
    for (app.side.items[0..app.side.item_count]) |item| switch (item.line) {
        .project => |head| try trace.print(arena, "[{s}]", .{
            app.side.projects[head.project].name.get(),
        }),
        .session => |row| try trace.print(arena, " {s};", .{app.session_id(row.index)}),
        else => {},
    };
    const expected = try std.mem.concat(arena, u8, &.{
        "[q] ", second, ";[", std.fs.path.basename(root), "] ", first, ";",
    });
    try testing.expectEqualStrings(expected, trace.items);

    // The launch folder opens again in its own group; no group is added.
    try testing.expect(link.open_folder(&app, &client, arena, root));
    try testing.expectEqualStrings(root, app.project_root());
    try testing.expectEqual(2, app.side.project_count);
    try testing.expectEqual(2, app.session_count());
}

// reference: src/gui/app_project_list.odin:17-31 (the launch dir, then each project of
// state.projects; a cwd that is not a folder is left out) and src/gui/main.odin:359 (seed)
test "app: a real host: at start each saved project loads into its own group" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var fixture: Fixture = .{};
    defer fixture.stop(io);
    try fixture.start(gpa, io, &.{ "--text", "ok" });
    var path_buffer: [256]u8 = undefined;
    const other_folder = try std.mem.print(&path_buffer, "{s}/q", .{fixture.root()});
    try ymir_client.fixture.init_project(gpa, io, fixture.root(), other_folder);
    var folder_buffer: [256]u8 = undefined;
    const other = try ymir_client.discover.real_folder(io, other_folder, &folder_buffer);
    var gone_buffer: [256]u8 = undefined;
    const gone = try std.mem.print(&gone_buffer, "{s}/gone", .{fixture.root()});

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var client: Client = try .init(gpa, io, .{ .name = "app-test-s", .timeout_ms = TIMEOUT_MS });
    defer client.deinit();
    try client.connect(fixture.host.?.socket_path());
    const hello = try client.handshake(arena);
    const launch: link.Project = .{ .id = hello.host.?.projects[0].id };
    const root = hello.host.?.projects[0].root;

    // A first run makes a session in each folder; the sidebar saves both folders.
    var first: App = .init(gpa);
    defer first.deinit();
    first.set_project_root(root);
    first.set_project(std.fs.path.basename(root));
    try link.start_sessions(&first, &client, arena, launch);
    first.intent = .create;
    try link.perform(&first, &client, arena, launch);
    const launch_session = try arena.dupe(u8, first.current().?);
    try testing.expect(link.open_folder(&first, &client, arena, other));
    first.intent = .create;
    try link.perform(&first, &client, arena, .{ .root = other });
    const other_session = try arena.dupe(u8, first.current().?);

    // The next start reads the saved list, with a folder that is gone since.
    var app: App = .init(gpa);
    defer app.deinit();
    app.set_project_root(root);
    app.set_project(std.fs.path.basename(root));
    for (first.ui_state.projects.items) |key| {
        try state_file.add_pin(gpa, &app.ui_state.projects, key);
    }
    var home_path_buffer: [256]u8 = undefined;
    const home_path = try std.mem.print(&home_path_buffer, "{s}/h", .{fixture.root()});
    var refused_buffer: [256]u8 = undefined;
    const refused = try ymir_client.discover.real_folder(io, home_path, &refused_buffer);
    try state_file.add_project(gpa, &app.ui_state, refused);
    try state_file.add_project(gpa, &app.ui_state, gone);
    try state_file.seed_projects(gpa, &app.ui_state, root);
    const roots = try link.saved_project_roots(&app, arena);
    try link.install_project_groups(&app, try link.fetch_project_groups(&client, arena, roots));
    try link.start_sessions(&app, &client, arena, launch);
    try testing.expectEqualStrings("", app.composer.notice());
    try testing.expect(!state_file.is_pinned(app.ui_state.projects.items, refused));
    try testing.expectEqual(2, app.session_count());

    sidebar.plan(&app);
    var trace: std.ArrayList(u8) = .empty;
    for (app.side.items[0..app.side.item_count]) |item| switch (item.line) {
        .project => |head| try trace.print(arena, "[{s}]", .{
            app.side.projects[head.project].name.get(),
        }),
        .session => |row| try trace.print(arena, " {s};", .{app.session_id(row.index)}),
        else => {},
    };
    const expected = try std.mem.concat(arena, u8, &.{
        "[q] ", other_session, ";[", std.fs.path.basename(root), "] ", launch_session, ";",
    });
    try testing.expectEqualStrings(expected, trace.items);
}

// no reference test: the reference makes a new session for a folder with none
// (src/gui/app_palette_test.odin:15); lesson 128 replaces it: no session and no runner
// until Start.
test "app: a real host: a folder with no session opens the start view and spawns no runner" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var fixture: Fixture = .{};
    defer fixture.stop(io);
    try fixture.start(gpa, io, &.{ "--text", "ok" });
    var path_buffer: [256]u8 = undefined;
    const other_folder = try std.mem.print(&path_buffer, "{s}/q", .{fixture.root()});
    try ymir_client.fixture.init_project(gpa, io, fixture.root(), other_folder);
    var folder_buffer: [256]u8 = undefined;
    const other = try ymir_client.discover.real_folder(io, other_folder, &folder_buffer);

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var client: Client = try .init(gpa, io, .{ .name = "app-test-s", .timeout_ms = TIMEOUT_MS });
    defer client.deinit();
    try client.connect(fixture.host.?.socket_path());
    const hello = try client.handshake(arena);
    const project: link.Project = .{ .id = hello.host.?.projects[0].id };
    var app: App = .init(gpa);
    defer app.deinit();
    try link.start_sessions(&app, &client, arena, project);
    try testing.expectEqual(0, app.session_count());

    try testing.expect(link.open_folder(&app, &client, arena, other));
    try testing.expectEqualStrings("", app.composer.notice());
    try testing.expectEqualStrings(other, app.project_root());
    try testing.expect(app.current() == null);
    try testing.expectEqual(0, app.session_count());

    // The host has no session for the folder: nothing was created.
    var check: App = .init(gpa);
    defer check.deinit();
    try link.start_sessions(&check, &client, arena, .{ .root = other });
    try testing.expectEqualStrings("", check.composer.notice());
    try testing.expectEqual(0, check.session_count());

    // Start chat makes the first session there.
    app.intent = .start_chat;
    try link.perform(&app, &client, arena, .{ .root = other });
    try testing.expect(app.current() != null);
    try testing.expectEqual(1, app.session_count());
}

// no reference test: `git grep -n "trust the project first" a0301b53d` finds nothing;
// Zig host refuses project-scope settings/write on untrusted folders, so Start screen draft
// model selection must stay in app.status and pin onto the new session when Start chat runs.
test "app: a real host: untrusted start view keeps draft model and pins it to the new session" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var fixture: Fixture = .{};
    defer fixture.stop(io);
    try fixture.start(gpa, io, &.{ "--text", "ok" });
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var path_buffer: [256]u8 = undefined;
    const other_folder = try std.mem.print(&path_buffer, "{s}/u", .{fixture.root()});
    try ymir_client.fixture.init_project(gpa, io, fixture.root(), other_folder);
    var folder_buffer: [256]u8 = undefined;
    const untrusted = try ymir_client.discover.real_folder(io, other_folder, &folder_buffer);

    var client: Client = try .init(gpa, io, .{ .name = "app-test-u", .timeout_ms = TIMEOUT_MS });
    defer client.deinit();
    try client.connect(fixture.host.?.socket_path());
    const hello = try client.handshake(arena);
    const project: link.Project = .{ .id = hello.host.?.projects[0].id };
    var app: App = .init(gpa);
    defer app.deinit();
    try link.start_sessions(&app, &client, arena, project);

    // Open an untrusted folder so settings/write scope=project returns conflict.
    try testing.expect(link.open_folder(&app, &client, arena, untrusted));
    try testing.expect(app.current() == null);
    try app.palette.fill(gpa, .{}, .{ .models = &.{
        .{ .provider = "antigravity", .id = "gemini-4-neon", .name = "Gemini 4 Neon (Antigravity)" },
    } }, &.{});

    const idx = for (app.palette.entries.items, 0..) |entry, i| {
        if (entry.kind == .model) break @as(u32, @intCast(i));
    } else return error.MissingModelEntry;
    app.intent = .{ .write_setting = .{ .model = idx } };
    try link.perform(&app, &client, arena, .{ .root = untrusted });
    try testing.expectEqualStrings("", app.composer.notice());
    try testing.expectEqualStrings("antigravity/gemini-4-neon", app.status.model());

    // Selecting Full access on an untrusted Start view keeps the draft mode and pins it on start.
    app.intent = .{ .write_setting = .{ .setting = .{
        .setting = status_file.MODE_SETTING,
        .value = @backingInt(status_file.Mode.full),
    } } };
    try link.perform(&app, &client, arena, .{ .root = untrusted });
    try testing.expectEqualStrings("", app.composer.notice());
    try testing.expectEqualStrings("full", app.status.value_name(status_file.MODE_SETTING).?);

    app.intent = .start_chat;
    try link.perform(&app, &client, arena, .{ .root = untrusted });
    try testing.expect(app.current() != null);
    try testing.expectEqualStrings("antigravity/gemini-4-neon", app.status.model());
    try testing.expectEqualStrings("full", app.status.value_name(status_file.MODE_SETTING).?);
}

// reference: src/gui/app_header.odin:122-127 (a model pick for ymir's agent is the last model)
// and src/gui/app_start_model_test.odin:12-13 (with nothing else set, a new session starts on
// the last model picked, src/session_launch/launch.odin:13-14).
test "app: a real host: the start view offers the last model picked when the project has none" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var fixture: Fixture = .{ .host_model = false };
    defer fixture.stop(io);
    try fixture.start(gpa, io, &.{ "--text", "ok" });
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var client: Client = try .init(gpa, io, .{ .name = "app-test-l", .timeout_ms = TIMEOUT_MS });
    defer client.deinit();
    try client.connect(fixture.host.?.socket_path());
    const hello = try client.handshake(arena);
    const project: link.Project = .{ .id = hello.host.?.projects[0].id };

    // A pick on the start view is the last model.
    var app: App = .init(gpa);
    defer app.deinit();
    try link.start_sessions(&app, &client, arena, project);
    try app.palette.fill(gpa, .{}, .{ .models = &.{
        .{ .provider = "fake", .id = "picked", .name = "Picked" },
    } }, &.{});
    const idx = for (app.palette.entries.items, 0..) |entry, i| {
        if (entry.kind == .model) break @as(u32, @intCast(i));
    } else return error.MissingModelEntry;
    app.intent = .{ .write_setting = .{ .model = idx } };
    try link.perform(&app, &client, arena, project);
    try testing.expectEqualStrings("fake/picked", app.ui_state.settings.last_model);

    // A folder with no model of its own: its start view shows the last model.
    var path_buffer: [256]u8 = undefined;
    const other_folder = try std.mem.print(&path_buffer, "{s}/n", .{fixture.root()});
    try ymir_client.fixture.init_project(gpa, io, fixture.root(), other_folder);
    var folder_buffer: [256]u8 = undefined;
    const other = try ymir_client.discover.real_folder(io, other_folder, &folder_buffer);
    var fresh: App = .init(gpa);
    defer fresh.deinit();
    try link.load_project_draft(&fresh, &client, arena, .{ .root = other });
    try testing.expectEqualStrings("", fresh.status.model());
    try state_file.set_font_name(gpa, &fresh.ui_state.settings.last_model, "fake/picked");
    try link.load_project_draft(&fresh, &client, arena, .{ .root = other });
    try testing.expectEqualStrings("fake/picked", fresh.status.model());
}

fn next_event(
    app: *App,
    client: *Client,
    arena: std.mem.Allocator,
    kind: wire.EventType,
) !wire.Event {
    for (0..MESSAGES_MAX) |_| {
        const message = try client.next_message(arena);
        try testing.expect(try link.apply(app, arena, message) != .resync);
        if (message == .event) {
            if (message.event.type == kind) return message.event;
            if (message.event.type == .@"request.opened") return error.UnexpectedApproval;
        }
    }
    return error.EventNotFound;
}

const Sandbox = enum { on, off };

fn set_sandbox(
    client: *Client,
    arena: std.mem.Allocator,
    session: []const u8,
    setting: Sandbox,
) !void {
    _ = try client.call(arena, .@"settings/write", .{
        .session = session,
        .scope = .session,
        .key = "sandbox",
        .value = .{ .string = @tagName(setting) },
    });
}

fn files_label(ctx: *const Context, label: []const u8) bool {
    const pane = ctx.box_of(ctx.find_tag("files_view") orelse return false) orelse return false;
    for (ctx.commands.items) |command| {
        if (command.kind != .text or !pane.contains(command.box.center())) continue;
        const span = command.kind.text.text;
        if (std.mem.eql(u8, ctx.text.items[span.start..][0..span.len], label)) return true;
    }
    return false;
}

fn files_click(t: *Testing, app: *App, ctx: *Context, tag: []const u8) !void {
    try t.click_tag(ctx, tag);
    _ = try t.settle(ctx, app);
}

// no reference test: git grep -n "plain-file" a0301b53d -- src/gui in
// the reference repo shows no reference Files list host test.
test "Files list: plain folder click opens text and Refresh finds a new path" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var fixture: Fixture = .{};
    defer fixture.stop(io);
    try fixture.start(gpa, io, &.{ "--text", "ok" });
    var path_buffer: [256]u8 = undefined;
    const folder = try std.mem.print(&path_buffer, "{s}/workspace/plain", .{fixture.root()});
    const parent = try std.Io.Dir.openDirAbsolute(io, fixture.root(), .{});
    defer parent.close(io);
    try parent.createDirPath(io, "workspace/plain");
    const dir = try std.Io.Dir.openDirAbsolute(io, folder, .{});
    defer dir.close(io);
    try dir.writeFile(io, .{ .sub_path = "plain-file.txt", .data = "plain text marker\n" });

    var client: Client = try .init(gpa, io, .{ .name = "files-test", .timeout_ms = TIMEOUT_MS });
    defer client.deinit();
    var memory: std.heap.ArenaAllocator = .init(gpa);
    defer memory.deinit();
    const arena = memory.allocator();
    try client.connect(fixture.host.?.socket_path());
    _ = try client.handshake(arena);
    const project: link.Project = .{ .root = folder };
    const created = try client.call(arena, .@"session/create", .{ .root = folder });
    var app: App = .init(gpa);
    defer app.deinit();
    try link.load_sessions(&app, &client, arena, project);
    try link.open(&app, &client, arena, created.session.id);
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1400, .height = 900 }, 1));
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    try files_click(&t, &app, ctx, "surf_plus");
    try files_click(&t, &app, ctx, "view_files");
    try testing.expect(files_label(ctx, "Loading paths…"));
    try testing.expect(!files_label(ctx, "No project files found"));
    try link.perform(&app, &client, arena, project);
    _ = try t.settle(ctx, &app);
    try testing.expect(files_label(ctx, "plain-file.txt"));
    try testing.expect(!files_label(ctx, "later.txt"));
    try files_click(&t, &app, ctx, "files_path");
    try testing.expect(files_label(ctx, "Loading file…"));
    try link.perform(&app, &client, arena, project);
    _ = try t.settle(ctx, &app);
    try testing.expect(files_label(ctx, "plain text marker"));
    // The active Files tab goes back to the tree (no second "Files" title under the strip).
    try files_click(&t, &app, ctx, "dock_tab_files");
    try testing.expect(files_label(ctx, "plain-file.txt"));
    try testing.expect(!files_label(ctx, "plain text marker"));
    try testing.expectError(error.Remote, client.call(arena, .@"fs/read", .{
        .session = created.session.id,
        .path = "../plain/plain-file.txt",
    }));
    try testing.expect(client.last_error.kind == .invalid_params);
    try dir.symLink(io, "../plain/plain-file.txt", "link.txt", .{});
    try testing.expectError(error.Remote, client.call(arena, .@"fs/read", .{
        .session = created.session.id,
        .path = "link.txt",
    }));
    try testing.expect(client.last_error.kind == .forbidden);
    try dir.deleteFile(io, "link.txt");
    const pane = ctx.find_tag("files_view") orelse return error.RegionMissing;
    try dir.writeFile(io, .{ .sub_path = "later.txt", .data = "" });
    _ = try t.settle(ctx, &app);
    try testing.expect(files_label(ctx, "plain-file.txt"));
    try testing.expect(!files_label(ctx, "later.txt"));
    try files_click(&t, &app, ctx, "files_refresh");
    try link.perform(&app, &client, arena, project);
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(pane, ctx.find_tag("files_view") orelse return error.RegionMissing);
    try testing.expect(files_label(ctx, "later.txt"));
    try testing.expect(files_label(ctx, "plain-file.txt"));
    // Check laid-out regions, not just the chosen view in app state.
    const regions = [_][]const u8{
        "title",         "side_search", "timeline",       "status", "prompt",
        "files_refresh", "dock_tabs",   "dock_tab_files",
    };
    for (regions) |tag| {
        const box = ctx.box_of(ctx.find_tag(tag) orelse return error.RegionMissing) orelse
            return error.RegionMissing;
        try testing.expect(box.width > 0 and box.height > 0);
    }
    try files_click(&t, &app, ctx, "center_plus");
    try files_click(&t, &app, ctx, "view_diff");
    try testing.expect(ctx.find_tag("diff_toolbar") != null);
    try testing.expect(ctx.find_tag("files_refresh") == null);

    try parent.createDirPath(io, "replacement/plain");
    try parent.writeFile(io, .{
        .sub_path = "replacement/plain/plain-file.txt",
        .data = "another folder's text",
    });
    try std.Io.Dir.rename(parent, "workspace", parent, "saved", io);
    try parent.symLink(io, "replacement", "workspace", .{ .is_directory = true });
    const pinned = try client.call(arena, .@"fs/read", .{
        .session = created.session.id,
        .path = "plain-file.txt",
    });
    try testing.expectEqualStrings("plain text marker\n", pinned.text orelse "");
}

fn git_in(
    gpa: std.mem.Allocator,
    io: std.Io,
    fixture: *const Fixture,
    args: []const []const u8,
) !void {
    var argv: [12][]const u8 = undefined;
    argv[0..7].* = .{ "git", "-C", fixture.project(), "-c", "user.email=t@t", "-c", "user.name=t" };
    @memcpy(argv[7..][0..args.len], args);
    const result = try ymir_client.fixture.safe_root.run_isolated(gpa, io, .{
        .root = fixture.root(),
        .home = fixture.root(),
        .tmp = fixture.root(),
        .state_dir = fixture.state_dir(),
        .project = fixture.project(),
        .extra_env = &.{.{ .name = "GIT_CONFIG_NOSYSTEM", .value = "1" }},
    }, .{
        .argv = argv[0 .. 7 + args.len],
        .timeout = .{ .duration = .{ .raw = .fromMilliseconds(TIMEOUT_MS), .clock = .awake } },
    });
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);
    if (result.term != .exited or result.term.exited != 0) return error.GitFailed;
}

// The old app's lesson docs/lessons/subagent-view/sidebar-git-counts.md: its check is that the
// sidebar counts equal the Changes view counts for one repository.
// no reference test: the reference test is an Odin git fixture (src/git/sidebar_counts_test.odin)
test "subagent diff: real host: sidebar count of a vcs/diff read equals Diff view totals" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var fixture: Fixture = .{};
    defer fixture.stop(io);
    try fixture.start(gpa, io, &.{ "--text", "ok" });
    const project = fixture.project();
    var dir = try std.Io.Dir.cwd().openDir(io, project, .{});
    defer dir.close(io);
    try dir.writeFile(io, .{ .sub_path = "a.txt", .data = "one\ntwo\nthree\n" });
    try dir.writeFile(io, .{ .sub_path = "old.txt", .data = "l1\nl2\nl3\nl4\nl5\nl6\nl7\nl8\n" });
    try git_in(gpa, io, &fixture, &.{ "add", "a.txt", "old.txt" });
    try git_in(gpa, io, &fixture, &.{ "commit", "-q", "-m", "base" });
    // An edit (+2 -1), a rename with one changed line (+1 -1), an untracked file (+2), and an
    // untracked file nobody can read: it is left out, and the other counts stay.
    try dir.writeFile(io, .{ .sub_path = "a.txt", .data = "one\nTWO\nthree\nfour\n" });
    try git_in(gpa, io, &fixture, &.{ "mv", "old.txt", "new.txt" });
    try dir.writeFile(io, .{ .sub_path = "new.txt", .data = "l1\nl2\nl3\nl4\nl5\nl6\nl7\nL8\n" });
    try dir.writeFile(io, .{ .sub_path = "u.txt", .data = "u1\nu2\n" });
    try dir.writeFile(io, .{ .sub_path = "secret.txt", .data = "s1\ns2\ns3\n" });
    const secret = try dir.openFile(io, "secret.txt", .{});
    defer secret.close(io);
    try secret.setPermissions(io, .fromMode(0o000));

    var client: Client = try .init(gpa, io, .{ .name = "app-test", .timeout_ms = TIMEOUT_MS });
    defer client.deinit();
    var memory: std.heap.ArenaAllocator = .init(gpa);
    defer memory.deinit();
    const arena = memory.allocator();
    try client.connect(fixture.host.?.socket_path());
    const hello = try client.handshake(arena);
    var app: App = .init(gpa);
    defer app.deinit();
    app.intent = .create;
    try link.perform(&app, &client, arena, .{ .id = hello.host.?.projects[0].id });
    const result = try client.call(arena, .@"vcs/diff", .{
        .session = app.current() orelse return error.NoSession,
        .against = "HEAD",
    });
    var renamed = false;
    for (result.files) |file| {
        if (file.status == .renamed) renamed = true;
        try testing.expect(!std.mem.eql(u8, file.path, "secret.txt"));
    }
    try testing.expect(renamed);

    // The Diff view's totals, loaded as `install_diff` loads them.
    const files = try ymir_client.diff.files_from_result(
        arena,
        result,
        @import("../pages/diff/diff_view.zig").FILES_MAX,
    );
    app.take_diff(files.files);
    const totals = app.diff.totals();
    try testing.expectEqual(5, totals.add);
    try testing.expectEqual(2, totals.del);

    // The sidebar's count of the same read.
    const SubagentDiff = @import("../pages/chat/subagents/SubagentDiff.zig");
    const candidate: SubagentDiff.Candidate = .{ .id = "w", .started_ms = 1, .class = .active };
    var picks: [SubagentDiff.READS_MAX]u32 = undefined;
    _ = app.subagent_diff.begin(&.{candidate}, 0, &picks);
    const read_counts = try SubagentDiff.count_result(arena, result);
    app.subagent_diff.finish(candidate, 0, .{ .counts = read_counts });
    const counts = app.subagent_diff.shown("w", false) orelse return error.TestExpectedCounts;
    try testing.expectEqual(totals.add, @as(u64, @intCast(counts.added)));
    try testing.expectEqual(totals.del, @as(u64, @intCast(counts.deleted)));
}

test "app: a real host: running codemode shows its layout before item.completed" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var fixture: Fixture = .{};
    defer fixture.stop(io);
    try fixture.start(gpa, io, &.{
        "--tool-name", "codemode",
        "--tool-args", "{\"code\":\"local a=1;local b=2;text(a+b)\"}",
        "--text",      "Done.",
    });

    var client: Client = try .init(gpa, io, .{ .name = "ldl-host", .timeout_ms = TIMEOUT_MS });
    defer client.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try client.connect(fixture.host.?.socket_path());
    const hello = try client.handshake(arena);
    const project: link.Project = .{ .id = hello.host.?.projects[0].id };

    var app: App = .init(gpa);
    defer app.deinit();
    try link.load_sessions(&app, &client, arena, project);
    const created = try client.call(arena, .@"session/create", .{ .project = project.id });
    try link.open(&app, &client, arena, created.session.id);
    _ = try client.call(arena, .@"turn/start", .{
        .session = created.session.id,
        .input = .{ .text = "run script" },
    });

    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1200, .height = 900 }, 1));
    defer t.deinit();

    var saw_running_display = false;
    var saw_completed = false;
    for (0..MESSAGES_MAX) |_| {
        const message = try client.next_message(arena);
        try testing.expect(try link.apply(&app, arena, message) != .resync);
        switch (message) {
            .event => |ev| {
                if (ev.type == .@"item.started") {
                    if (ev.item) |id| if (app.timeline.find(id)) |idx| {
                        const r = app.timeline.row(idx);
                        if (r.kind == .tool_call and r.state != .pending) {
                            try testing.expectEqual(.running, r.state);
                            app.view.set_open(idx, true);
                            app.view.groups_open.set(idx);
                            _ = try t.settle(ctx, &app);
                            const shown = app.view.lua_displays.get(idx) orelse
                                return error.TestExpectedLuaDisplay;
                            try testing.expectEqualStrings(
                                "local a = 1;\nlocal b = 2;\ntext(a + b)",
                                shown.script.text,
                            );
                            var display_lines: u32 = 0;
                            for (app.view.row_lines(idx)) |line| {
                                if (line.kind == .code and line.input and line.display) {
                                    display_lines += 1;
                                }
                            }
                            try testing.expectEqual(@as(u32, 3), display_lines);
                            const frame = t.recorded();
                            try testing.expect(std.mem.find(u8, frame, "\"local\"") != null);
                            try testing.expect(std.mem.find(u8, frame, "\"text\"") != null);
                            saw_running_display = true;
                        }
                    };
                } else if (ev.type == .@"item.completed") {
                    if (ev.item) |id| if (app.timeline.find(id)) |idx| {
                        if (app.timeline.row(idx).kind == .tool_call) saw_completed = true;
                    };
                } else if (ev.type == .@"turn.completed") {
                    break;
                }
            },
            .request, .host_closing, .unknown => {},
        }
    }
    try testing.expect(saw_running_display);
    try testing.expect(saw_completed);
}

test "link: host_closing with close_clients sets quit_dialog.go to host_closing" {
    var app: App = .init(testing.allocator);
    defer app.deinit();

    try testing.expectEqual(null, app.quit_dialog.go);
    try testing.expectEqual(
        ymir_client.timeline.Change.ignored,
        try link.apply(&app, testing.allocator, .{ .host_closing = .{ .close_clients = false } }),
    );
    try testing.expectEqual(null, app.quit_dialog.go);
    try testing.expectEqual(
        ymir_client.timeline.Change.applied,
        try link.apply(&app, testing.allocator, .{ .host_closing = .{ .close_clients = true } }),
    );
    try testing.expectEqual(.host_closing, app.quit_dialog.go);
}

test "app: a real host: open_folder leaves session and No project start_chat sends draft" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var fixture: Fixture = .{};
    defer fixture.stop(io);
    try fixture.start(gpa, io, &.{ "--text", "ok-reply" });
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var client: Client = try .init(gpa, io, .{ .name = "app-test-hub", .timeout_ms = TIMEOUT_MS });
    defer client.deinit();
    try client.connect(fixture.host.?.socket_path());
    const hello = try client.handshake(arena);
    const project_id = hello.host.?.projects[0].id;
    const project: link.Project = .{ .id = project_id };

    var root_buf: [256]u8 = undefined;
    const root = try ymir_client.discover.real_folder(io, fixture.project(), &root_buf);
    var scratch_buf: [256]u8 = undefined;
    const scratch = try std.mem.print(&scratch_buf, "{s}/ymir-scratch", .{fixture.root()});

    var app: App = .init(gpa);
    defer app.deinit();
    app.set_project_root(root);
    app.set_project(std.fs.path.basename(root));
    app.set_no_project_root(scratch);
    try link.start_sessions(&app, &client, arena, project);

    // Start a regular session in the project first.
    app.intent = .start_chat;
    try link.perform(&app, &client, arena, project);
    const first_session = try arena.dupe(u8, app.current() orelse return error.NoSession);

    // Opening the same folder while a session is open leaves the session for the Home Hub.
    try testing.expect(link.open_folder(&app, &client, arena, root));
    try testing.expectEqual(null, app.current());
    try testing.expect(app.start_worktree.focus_draft);
    try testing.expect(!app.start_worktree.no_project);

    // Selecting "No project" with a draft prompt creates the scratch folder lazily, opens a loose
    // session, sends the draft prompt, and clears the draft.
    app.start_worktree.no_project = true;
    const msg = "Hello without a project";
    @memcpy(app.start_worktree.draft_bytes[0..msg.len], msg);
    app.start_worktree.draft_len = @intCast(msg.len);
    app.intent = .start_chat;
    try link.perform(&app, &client, arena, .{ .root = root });

    const np_session = app.current() orelse return error.NoSession;
    try testing.expect(!std.mem.eql(u8, first_session, np_session));
    try testing.expectEqualStrings("", app.start_worktree.draft());
    try testing.expect(!app.start_worktree.no_project);
    try testing.expectEqualStrings("No project", app.project_name());
    const np_idx = app.find_session(np_session) orelse return error.SessionNotListed;
    try testing.expect(app.side.projects[app.sessions.items[np_idx].project].loose);
}
