//! Session lifecycle, stop turn, end-lock logic, panel swap, idle release, close, kickoff/held.

const std = @import("std");
const builtin = @import("builtin");
const titan = @import("titan");
const ymir_client = @import("ymir_client");
const app_file = @import("../app.zig");
const App = app_file.App;
const Intent = app_file.Intent;
const EndSession = @import("../layouts/overlays/EndSession.zig");
const session_views = @import("../state/session_views.zig");
const link = @import("../services/link.zig");
const FakeHost = @import("../services/link_test.zig").FakeHost;

const Client = ymir_client.Client;
const wire = ymir_client.wire;
const testing = std.testing;
const gpa = testing.allocator;

// reference: src/gui/app_end_session.odin:54
test "session end: turn_runs, stop_turn, and row menu Stop turn / Close session" {
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_sessions(&.{
        .{ .id = "s_cur", .title = "Current", .status = .idle },
        .{ .id = "s_bg", .title = "Background", .status = .running },
    });
    try app.set_current("s_cur");
    try testing.expect(!app.turn_runs(0));
    try testing.expect(app.turn_runs(1));

    app.timeline.turn_status = .running;
    try testing.expect(app.turn_runs(0));

    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 1000, .height = 600 }, 1));
    defer t.deinit();
    _ = try t.settle(ctx, &app);

    const pos = try titan.testing.Testing.center_of(ctx, "session_1");
    try t.push(.{ .mouse = .{ .button = .right, .action = .press, .position = pos } });
    _ = try t.settle(ctx, &app);
    try testing.expect(ctx.find_tag("session_stop_turn") != null);
    try testing.expectEqual(null, ctx.find_tag("session_close"));
    try t.click_tag(ctx, "session_stop_turn");
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(Intent{ .stop_turn = 1 }, app.intent);

    // Current session row menu includes both Stop turn and Close session.
    const pos0 = try titan.testing.Testing.center_of(ctx, "session_0");
    try t.push(.{ .mouse = .{ .button = .right, .action = .press, .position = pos0 } });
    _ = try t.settle(ctx, &app);
    try testing.expect(ctx.find_tag("session_stop_turn") != null);
    try testing.expect(ctx.find_tag("session_close") != null);

    if (builtin.os.tag == .windows) return;
    const io = std.testing.io;
    var host: FakeHost = try .init(io);
    defer host.deinit(io);
    var client: Client = try .init(gpa, io, .{ .name = "stop-test", .timeout_ms = 10_000 });
    defer client.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try client.connect(host.path());
    var peer = try host.server.accept(io);
    defer peer.close(io);
    var writer = peer.writer(io, &.{});
    try writer.interface.writeAll("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"seq\":1}}\n");

    app.stop_turn(1, 500);
    try link.perform(&app, &client, arena, .{ .id = "p_1" });
    try testing.expectEqualStrings("", app.composer.notice());
    var buf: [512]u8 = undefined;
    var reader = peer.reader(io, &buf);
    const req = (try reader.interface.takeDelimiter('\n')) orelse return error.NoRequest;
    try testing.expect(std.mem.find(u8, req, "\"method\":\"turn/interrupt\"") != null);
    try testing.expect(std.mem.find(u8, req, "\"session\":\"s_bg\"") != null);
}

// reference: src/gui/app_end_session.odin:139
test "session end: end_lock_step, end_lock_decide, and format_in_use" {
    var tries: u32 = 0;
    try testing.expectEqual(
        EndSession.LockStep.acquired,
        EndSession.end_lock_step(true, false, &tries),
    );
    try testing.expectEqual(
        EndSession.LockStep.held_outside,
        EndSession.end_lock_step(false, false, &tries),
    );
    try testing.expectEqual(
        EndSession.LockStep.retry,
        EndSession.end_lock_step(false, true, &tries),
    );
    try testing.expectEqual(@as(u32, 1), tries);
    tries = EndSession.END_LOCK_TRIES_MAX;
    try testing.expectEqual(
        EndSession.LockStep.held_outside,
        EndSession.end_lock_step(false, true, &tries),
    );

    try testing.expectEqual(
        EndSession.LockOutcome.acquired,
        EndSession.end_lock_decide(true, "", false, false, false, false),
    );
    try testing.expectEqual(
        EndSession.LockOutcome.ask_busy,
        EndSession.end_lock_decide(false, "a turn runs", false, false, false, false),
    );
    try testing.expectEqual(
        EndSession.LockOutcome.host_error,
        EndSession.end_lock_decide(false, "conflict", false, false, true, false),
    );
    try testing.expectEqual(
        EndSession.LockOutcome.acquired,
        EndSession.end_lock_decide(false, "", true, false, true, true),
    );
    try testing.expectEqual(
        EndSession.LockOutcome.held_outside,
        EndSession.end_lock_decide(false, "", false, false, true, true),
    );

    var buf: [256]u8 = undefined;
    try testing.expectEqualStrings(
        "This session is in use: stop its agent or close it, then try again",
        EndSession.format_in_use(&buf, ""),
    );
    try testing.expectEqualStrings(
        "This session is in use (a turn runs): stop its agent or close it, then try again",
        EndSession.format_in_use(&buf, "a turn runs"),
    );
}

// reference: src/gui/app_end_session.odin:108
test "session end: end_session closes open current session and handles unavailable trash RPC" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var host: FakeHost = try .init(io);
    defer host.deinit(io);
    var client: Client = try .init(gpa, io, .{ .name = "end-trash", .timeout_ms = 10_000 });
    defer client.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try client.connect(host.path());
    var peer = try host.server.accept(io);
    defer peer.close(io);
    var writer = peer.writer(io, &.{});
    try writer.interface.writeAll("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"closed\":true}}\n");

    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_sessions(&.{
        .{ .id = "s_1", .title = "One", .status = .idle },
        .{ .id = "s_2", .title = "Two", .status = .idle },
    });
    try app.set_current("s_2");
    try app.set_current("s_1");
    app.prompt_wait = true;
    var blocked_end: EndSession.Taken = .{
        .session_bytes = undefined,
        .session_len = 3,
        .trash = false,
    };
    @memcpy(blocked_end.session_bytes[0..3], "s_1");
    app.end_taken = blocked_end;
    app.intent = .end_session;
    try link.perform(&app, &client, arena, .{ .id = "p_1" });
    try testing.expectEqualStrings(EndSession.STILL_OPEN_TEXT, app.toasts.items()[0].text());

    // Once unblocked, trash=true closes local view, sends session/close, and informs about trash.
    app.prompt_wait = false;
    var trash_end = blocked_end;
    trash_end.trash = true;
    app.end_taken = trash_end;
    app.intent = .end_session;
    try link.perform(&app, &client, arena, .{ .id = "p_1" });
    try testing.expectEqual(@as(?usize, null), app.find_open("s_1"));
    const items = app.toasts.items();
    try testing.expectEqualStrings(
        "Move to Trash is not available on this host",
        items[items.len - 1].text(),
    );
}

// reference: src/gui/app_sessions.odin:187
test "sessions: find_open, replaceable, guards, and ymir_status" {
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_sessions(&.{
        .{ .id = "s_a", .title = "A", .status = .idle },
        .{ .id = "s_b", .title = "B", .status = .running },
        .{ .id = "s_c", .title = "C", .status = .interrupted },
    });
    try app.set_current("s_a");
    try testing.expect(app.find_open("s_a") != null);
    try testing.expectEqual(@as(?usize, null), app.find_open("s_b"));
    try testing.expect(app.replaceable());
    try testing.expect(app.replaceable_session("s_a"));

    app.composer.set_text("draft");
    try testing.expect(!app.replaceable());
    app.composer.set_text("");

    app.session_up = false;
    try testing.expect(app.ymir_starting());
    try testing.expectEqualStrings("Starting the agent…", app.send_blocked().?);
    app.session_up = true;
    try testing.expect(!app.ymir_starting());
    try testing.expectEqual(@as(?[]const u8, null), app.send_blocked());

    app.prompt_wait = true;
    try testing.expect(app.awaiting());
    try testing.expectEqualStrings(
        "Waiting for the agent to take the prompt",
        app.switch_blocked().?,
    );
    app.prompt_wait = false;

    app.switching = true;
    try testing.expectEqualStrings("Opening the session…", app.switch_blocked().?);
    app.switching = false;

    try testing.expectEqual(@as(?app_file.RowStatus, null), app.ymir_status(0));
    try testing.expectEqual(@as(?app_file.RowStatus, .running), app.ymir_status(1));
    try testing.expectEqual(@as(?app_file.RowStatus, .failed), app.ymir_status(2));
    app.timeline.turn_status = .running;
    try testing.expectEqual(@as(?app_file.RowStatus, .running), app.ymir_status(0));
    app.timeline.turn_status = .failed;
    try testing.expectEqual(@as(?app_file.RowStatus, .failed), app.ymir_status(0));
}

// reference: src/gui/app_sessions.odin:303
test "sessions: panel_swap preserves right panel and release_tick honors idle and keep" {
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_current("s_0");
    try testing.expect(app.panels.shown(.right));
    app.panels.toggle(.right);
    try testing.expect(!app.panels.shown(.right));

    // Switching to s_1 keeps its own right-panel state; switching back restores hidden for s_0.
    try app.set_current("s_1");
    app.panels.hidden.set(.right, false);
    try app.set_current("s_0");
    try testing.expect(!app.panels.shown(.right));
    try app.set_current("s_1");
    try testing.expect(app.panels.shown(.right));

    // Create 10 visited sessions to exceed RELEASE_KEEP (8).
    var id_buf: [16]u8 = undefined;
    var i: u32 = 2;
    while (i < 11) : (i += 1) {
        const id = std.mem.print(&id_buf, "s_{d}", .{i}) catch unreachable;
        app.toasts.live_ms = @as(u64, i) * 1000;
        try app.set_current(id);
    }
    const idx0 = app.find_open("s_0").?;
    try testing.expect(app.releasable(idx0));
    const released_keep = app.release_tick(12_000);
    try testing.expect(released_keep >= 1);
    try testing.expect(app.views.items[idx0].released);

    // Idle >= RELEASE_IDLE_MS releases even within the newest 8.
    const idx9 = app.find_open("s_9").?;
    try testing.expect(!app.views.items[idx9].released);
    const released_idle = app.release_tick(12_000 + session_views.RELEASE_IDLE_MS);
    try testing.expect(released_idle >= 1);
    try testing.expect(app.views.items[idx9].released);
}

// reference: src/gui/app_sessions.odin:423
test "sessions: close_session switches to MRU, close_key cascades, reopen_candidates caps at 8" {
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_sessions(&.{
        .{ .id = "s_1", .title = "First", .status = .idle },
        .{ .id = "s_2", .title = "Second", .status = .idle },
        .{ .id = "s_3", .title = "Third", .status = .idle },
    });
    app.toasts.live_ms = 100;
    try app.set_current("s_1");
    app.toasts.live_ms = 200;
    try app.set_current("s_2");
    app.toasts.live_ms = 300;
    try app.set_current("s_3");

    var out: [session_views.REOPEN_MAX][]const u8 = undefined;
    const cand_n = app.reopen_candidates("s_3", &out);
    try testing.expectEqual(@as(usize, 2), cand_n);

    // Close background s_1.
    try testing.expectEqual(app_file.CloseOutcome.closed, app.close_session("s_1", true, 400));
    try testing.expectEqual(@as(?usize, null), app.find_open("s_1"));
    try testing.expectEqualStrings("Closed session First", app.toasts.items()[0].text());

    // Close current s_3 -> switches to MRU s_2.
    try testing.expectEqual(app_file.CloseOutcome.switched, app.close_session("s_3", false, 500));
    try testing.expectEqual(Intent{ .open = 1 }, app.take_intent());

    // Cmd+W (close_key): Settings -> subagent tab -> never closes Main.
    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    try app.set_current("s_2");
    try app.subagents.update(.{ .session = "w_1", .state = "running" });
    app.open_subagent(0);
    app.settings_window.shown = true;

    try testing.expect(app.close_key(ctx));
    try testing.expect(!app.settings_window.shown);
    try testing.expect(app.active_subagent_tab() != null);

    try testing.expect(app.close_key(ctx));
    try testing.expectEqual(@as(?u32, null), app.active_subagent_tab());

    try testing.expect(!app.close_key(ctx));
    try testing.expectEqualStrings("s_2", app.current().?);
}

// reference: src/gui/app_sessions.odin:558
test "sessions: ymir_exit_text formats code, signal, detail and apply_parked updates status" {
    var buf: [256]u8 = undefined;
    try testing.expectEqualStrings("The agent exited", App.ymir_exit_text(&buf, null, null, ""));
    try testing.expectEqualStrings(
        "The agent exited with code 2: bad config",
        App.ymir_exit_text(&buf, 2, null, "bad config"),
    );
    try testing.expectEqualStrings(
        "The agent was stopped by SIGKILL",
        App.ymir_exit_text(&buf, null, 9, ""),
    );

    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_sessions(&.{
        .{ .id = "s_cur", .title = "Cur", .status = .idle },
        .{ .id = "s_bg", .title = "Old", .status = .idle },
    });
    try app.set_current("s_cur");
    _ = try app.queues.get(gpa, "s_cur");
    _ = try app.queues.get(gpa, "s_bg");
    app.queues.slot_for("s_bg").?.watching = true;

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ev = try std.json.parseFromSliceLeaky(wire.Event, arena,
        \\{"session":"s_bg","seq":3,"type":"turn.started","data":{"turn":"t_9"}}
    , .{});
    const applied = try link.apply(&app, arena, .{ .event = ev });
    try testing.expectEqual(.applied, applied);
    try testing.expectEqual(wire.SessionStatus.running, app.session_status(1));
}

// reference: src/gui/app_sessions.odin:666
test "sessions: auto_skills_tick, kickoff_tick, and send_holds / held_tick" {
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_sessions(&.{
        .{ .id = "s_1", .title = "One", .status = .idle },
        .{ .id = "s_2", .title = "Two", .status = .idle },
    });
    try app.set_current("s_1");
    app.session_up = true;

    // Auto-skills tick finds configured skill not yet enabled.
    app.set_auto_skills(&.{"zig-lang"});
    try app.palette.fill(gpa, .{
        .commands = &.{},
        .skills = &.{.{ .name = "zig-lang", .description = "Zig" }},
    }, .{ .models = &.{} }, &.{});
    const skill_idx = app.auto_skills_tick() orelse return error.MissingAutoSkill;
    app.palette.entries.items[skill_idx].on = true;
    try testing.expectEqual(@as(?u32, null), app.auto_skills_tick());

    // Kickoff tick submits when ready, or restores draft if agent exited.
    app.set_kickoff("start here");
    try testing.expect(app.kickoff_tick());
    try testing.expectEqualStrings("start here", app.composer.text());
    try testing.expectEqual(Intent{ .submit = .queue }, app.take_intent());

    app.set_kickoff("restore on exit");
    app.agent_exited = true;
    try testing.expect(!app.kickoff_tick());
    try testing.expectEqualStrings("restore on exit", app.composer.text());
    try testing.expectEqual(Intent.none, app.take_intent());
    app.agent_exited = false;

    // Held send defers while starting and replays only for its owning session.
    app.session_up = false;
    try testing.expect(app.send_holds());
    app.composer.set_text("deferred prompt");
    app.hold_send(.steer);
    try testing.expectEqual(@as(?wire.TurnMode, null), app.held_tick());

    app.session_up = true;
    try testing.expectEqual(@as(?wire.TurnMode, .steer), app.held_tick());

    // Switching sessions drops a held send that belonged to s_1.
    app.session_up = false;
    app.hold_send(.queue);
    try app.set_current("s_2");
    app.session_up = true;
    try testing.expectEqual(@as(?wire.TurnMode, null), app.held_tick());
}

// PERF-2 trace: the app keeps no timeline of an inactive session. A switch back loads only
// the snapshot that the subscribe reply carries (the `auto` tail), so a replay stays bounded.
test "sessions: a switch back loads only its snapshot; no inactive history stays" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const scratch = arena.allocator();
    var app: App = .init(gpa);
    defer app.deinit();
    const first = try std.json.parseFromSliceLeaky(wire.Snapshot, scratch,
        \\{"snapshot_seq":3,"session":{"id":"s_a","status":"idle","last_seq":3},"items":[
        \\ {"id":"i_1","kind":"user_message","status":"completed","data":{"text":"one"}},
        \\ {"id":"i_2","kind":"agent_message","status":"completed","data":{"text":"two"}},
        \\ {"id":"i_3","kind":"user_message","status":"completed","data":{"text":"three"}}]}
    , .{});
    try app.load_current(scratch, "s_a", &first, .existing);
    try testing.expectEqual(@as(u32, 3), app.timeline.row_count());

    const other = try std.json.parseFromSliceLeaky(wire.Snapshot, scratch,
        \\{"snapshot_seq":1,"session":{"id":"s_b","status":"idle","last_seq":1},"items":[
        \\ {"id":"b_1","kind":"user_message","status":"completed","data":{"text":"b"}}]}
    , .{});
    try app.load_current(scratch, "s_b", &other, .existing);
    try testing.expectEqual(@as(u32, 1), app.timeline.row_count());
    try testing.expectEqual(@as(?u32, null), app.timeline.find("i_1"));
    try testing.expect(app.find_open("s_a") != null);

    // The tail of a longer history: the older rows come back by page, not with the switch.
    const tail = try std.json.parseFromSliceLeaky(wire.Snapshot, scratch,
        \\{"snapshot_seq":4,"session":{"id":"s_a","status":"idle","last_seq":4},"items":[
        \\ {"id":"i_3","kind":"user_message","status":"completed","data":{"text":"three"}},
        \\ {"id":"i_4","kind":"agent_message","status":"completed","data":{"text":"four"}}],
        \\ "history_cursor":"3"}
    , .{});
    try app.load_current(scratch, "s_a", &tail, .existing);
    try testing.expectEqual(@as(u32, 2), app.timeline.row_count());
    try testing.expectEqual(@as(?u32, null), app.timeline.find("i_1"));
    try testing.expectEqual(@as(?u32, null), app.timeline.find("b_1"));
    try testing.expectEqualStrings("four", app.timeline.row(1).body);
    try testing.expectEqual(@as(i64, 4), app.timeline.last_seq);
    try testing.expectEqualStrings("3", app.timeline.history_cursor().?);
}
