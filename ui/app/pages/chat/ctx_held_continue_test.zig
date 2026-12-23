//! Context meter thresholds/compress, held mail Continue button, and pending continuation card.

const std = @import("std");
const builtin = @import("builtin");
const titan = @import("titan");
const ymir_client = @import("ymir_client");
const App = @import("../../app.zig").App;
const Intent = @import("../../app.zig").Intent;
const status_file = @import("../../layouts/status/status.zig");
const Continuation = @import("Continuation.zig");
const link = @import("../../services/link.zig");
const FakeHost = @import("../../services/link_test.zig").FakeHost;

const Client = ymir_client.Client;
const wire = ymir_client.wire;
const testing = std.testing;
const gpa = testing.allocator;

// reference: src/gui/app_ctxmeter.odin:26
test "ctx meter: ring color switches at 70 and 90 percent" {
    try testing.expectEqual(titan.command.ColorToken.muted, status_file.ring_color(0));
    try testing.expectEqual(titan.command.ColorToken.muted, status_file.ring_color(69));
    try testing.expectEqual(titan.command.ColorToken.warning, status_file.ring_color(70));
    try testing.expectEqual(titan.command.ColorToken.warning, status_file.ring_color(89));
    try testing.expectEqual(titan.command.ColorToken.danger, status_file.ring_color(90));
    try testing.expectEqual(titan.command.ColorToken.danger, status_file.ring_color(100));
}

// reference: src/gui/app_center.odin:279 (Esc closes ctx_open, takes the key, and does no
// queue edit end or stop)
test "ctx meter: Esc closes the popup and keeps the draft" {
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_sessions(&.{.{ .id = "s_ctx", .title = "Ctx", .status = .idle }});
    try app.set_current("s_ctx");
    app.status.set_stats(.{
        .tokens = 42_000,
        .context_tokens = 42_000,
        .context_window = 100_000,
    });
    app.composer.set_text("keep my draft");

    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 1000, .height = 600 }, 1));
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    try t.click_tag(ctx, "status_ctx");
    _ = try t.settle(ctx, &app);
    try testing.expect(ctx.find_tag("status_ctx_popover") != null);

    try t.push(.{ .key = .{ .code = .escape, .action = .press } });
    _ = try t.settle(ctx, &app);
    try testing.expect(!app.status.context_open);
    try testing.expectEqual(null, ctx.find_tag("status_ctx_popover"));
    try testing.expectEqualStrings("keep my draft", app.composer.text());
    try testing.expectEqual(Intent.none, app.intent);
}

// reference: src/gui/app_ctxmeter.odin:49
test "ctx meter: popup shows Compress for ymir, hides for claude-code, and sends /compact" {
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_sessions(&.{.{ .id = "s_ctx", .title = "Ctx", .status = .idle }});
    try app.set_current("s_ctx");
    app.status.set_stats(.{
        .tokens = 42_000,
        .context_tokens = 42_000,
        .context_window = 100_000,
        .input = 25_000,
        .output = 5_000,
        .cache_read = 12_000,
        .cost = 0.15,
    });
    app.composer.set_text("keep my draft");

    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 1000, .height = 600 }, 1));
    defer t.deinit();
    _ = try t.settle(ctx, &app);

    try t.click_tag(ctx, "status_ctx");
    _ = try t.settle(ctx, &app);
    try testing.expect(app.status.context_open);
    try testing.expect(ctx.find_tag("status_ctx_compact") != null);
    try testing.expect(ctx.find_tag("status_ctx_compress") != null);

    // Claude Code backend hides Compress (reference app_ctxmeter.odin:96).
    app.status.set_setting(.{ .key = "model", .value = .{ .string = "claude-code/sonnet" } });
    _ = try t.settle(ctx, &app);
    try testing.expect(ctx.find_tag("status_ctx_compact") != null);
    try testing.expectEqual(null, ctx.find_tag("status_ctx_compress"));

    // Back to a regular model: click Compress -> toast + .compress intent.
    app.status.set_setting(.{ .key = "model", .value = .{ .string = "anthropic/claude-sonnet" } });
    _ = try t.settle(ctx, &app);
    try t.click_tag(ctx, "status_ctx_compress");
    _ = try t.settle(ctx, &app);
    try testing.expect(!app.status.context_open);
    try testing.expectEqual(Intent.compress, app.intent);
    const toasts = app.toasts.items();
    try testing.expect(toasts.len >= 1);
    try testing.expectEqualStrings(
        "The context is compressed on the next request",
        toasts[toasts.len - 1].text(),
    );

    if (builtin.os.tag == .windows) return;
    const io = std.testing.io;
    var host: FakeHost = try .init(io);
    defer host.deinit(io);
    var client: Client = try .init(gpa, io, .{ .name = "ctx-test", .timeout_ms = 10_000 });
    defer client.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try client.connect(host.path());
    var peer = try host.server.accept(io);
    defer peer.close(io);
    var writer = peer.writer(io, &.{});
    try writer.interface.writeAll(
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"item\":\"i_1\",\"queued\":false,\"seq\":1}}\n",
    );

    try link.perform(&app, &client, arena, .{ .id = "p_1" });
    try testing.expectEqualStrings("", app.composer.notice());
    var buf: [512]u8 = undefined;
    var reader = peer.reader(io, &buf);
    const req = (try reader.interface.takeDelimiter('\n')) orelse return error.NoRequest;
    try testing.expect(std.mem.find(u8, req, "\"method\":\"turn/start\"") != null);
    try testing.expect(std.mem.find(u8, req, "\"text\":\"/compact\"") != null);
    try testing.expectEqualStrings("keep my draft", app.composer.text());
}

// reference: src/gui/app_ctxmeter.odin:115
test "ctx meter: compact_now blocks while running, compacting or switching" {
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_current("s_1");

    app.timeline.turn_status = .running;
    try testing.expect(!app.compact_now(100));
    try testing.expectEqual(Intent.none, app.take_intent());
    try testing.expectEqualStrings("Wait until the run has finished", app.toasts.items()[0].text());

    app.timeline.turn_status = .completed;
    app.timeline.running_compactions = 1;
    try testing.expect(!app.compact_now(200));
    try testing.expectEqual(Intent.none, app.take_intent());

    app.timeline.running_compactions = 0;
    app.switching = true;
    try testing.expect(!app.compact_now(300));
    try testing.expectEqual(Intent.none, app.take_intent());

    app.switching = false;
    try testing.expect(app.compact_now(400));
    try testing.expectEqual(Intent.compact, app.take_intent());
}

// reference: src/gui/app_held.odin:15
test "held mail: inbox.updated shows Continue button and sends /ymir-continue without draft" {
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_sessions(&.{.{ .id = "s_held", .title = "Held", .status = .idle }});
    try app.set_current("s_held");
    app.composer.set_text("untouched draft");

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const event = try std.json.parseFromSliceLeaky(wire.Event, arena,
        \\{"session":"s_held","seq":5,"type":"inbox.updated",
        \\ "data":{"count":2,"items":[{"id":"m1","from":"w1","text":"done"},
        \\ {"id":"m2","from":"w2","text":"check"}]}}
    , .{});
    const applied = try link.apply(&app, arena, .{ .event = event });
    try testing.expectEqual(.applied, applied);
    try testing.expectEqual(@as(u32, 2), app.status.held_count);

    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 1600, .height = 600 }, 1));
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    try testing.expect(ctx.find_tag("status_held_continue") != null);
    try testing.expect(std.mem.find(u8, t.recorded(), "Continue · 2 waiting") != null);

    // Suppressed while switching or when agent exited.
    app.agent_exited = true;
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(null, ctx.find_tag("status_held_continue"));
    app.agent_exited = false;
    _ = try t.settle(ctx, &app);
    try testing.expect(ctx.find_tag("status_held_continue") != null);

    try t.click_tag(ctx, "status_held_continue");
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(@as(u32, 0), app.status.held_count);
    try testing.expectEqual(Intent.held_continue, app.intent);

    if (builtin.os.tag == .windows) return;
    const io = std.testing.io;
    var host: FakeHost = try .init(io);
    defer host.deinit(io);
    var client: Client = try .init(gpa, io, .{ .name = "held-test", .timeout_ms = 10_000 });
    defer client.deinit();
    try client.connect(host.path());
    var peer = try host.server.accept(io);
    defer peer.close(io);
    var writer = peer.writer(io, &.{});
    try writer.interface.writeAll(
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"item\":\"i_2\",\"queued\":false,\"seq\":2}}\n",
    );

    try link.perform(&app, &client, arena, .{ .id = "p_1" });
    try testing.expectEqualStrings("", app.composer.notice());
    var buf: [512]u8 = undefined;
    var reader = peer.reader(io, &buf);
    const req = (try reader.interface.takeDelimiter('\n')) orelse return error.NoRequest;
    try testing.expect(std.mem.find(u8, req, "\"method\":\"turn/start\"") != null);
    try testing.expect(std.mem.find(u8, req, "\"text\":\"/ymir-continue\"") != null);
    try testing.expectEqualStrings("untouched draft", app.composer.text());
}

// reference: src/gui/app_continue.odin:12
test "continuation: ready requires registered extension continue_at command" {
    var c: Continuation = .{};
    c.set(1_700_000_000_000, false, "in 5 min", "Run checks");
    try testing.expect(!c.ready(false, false));

    c.set_from_commands(&.{.{ .name = "continue_at", .source = "builtin" }});
    try testing.expect(!c.ready(false, false));

    c.set_from_commands(&.{.{ .name = "continue_at", .source = "extension" }});
    try testing.expect(c.ready(false, false));
    try testing.expect(!c.ready(true, false));
    try testing.expect(!c.ready(false, true));

    c.clear();
    try testing.expect(!c.ready(false, false));
}

// reference: src/gui/app_continue.odin:28
test "continuation: banner renders state, first line, and runs /continue_at silently" {
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_sessions(&.{.{ .id = "s_cont", .title = "Cont", .status = .idle }});
    try app.set_current("s_cont");
    app.composer.set_text("user draft stays");
    app.continuation.set(1_700_000_000_000, false, "at 14:30", "First line\nSecond line");

    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 1000, .height = 600 }, 1));
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    try testing.expect(ctx.find_tag("continuation_card") != null);
    try testing.expect(std.mem.find(u8, t.recorded(), "\"Continuation pending\"") != null);
    try testing.expect(std.mem.find(u8, t.recorded(), "\"First line\"") != null);
    try testing.expect(std.mem.find(u8, t.recorded(), "Second line") == null);

    // Disabled until continue_at extension command is registered.
    try t.click_tag(ctx, "continue_cancel");
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(Intent.none, app.intent);

    // Waiting state + registered extension command enables action.
    app.continuation.waiting = true;
    app.continuation.set_from_commands(&.{.{ .name = "continue_at", .source = "extension" }});
    _ = try t.settle(ctx, &app);
    try testing.expect(
        std.mem.find(u8, t.recorded(), "\"Waiting for the agent to become idle\"") != null,
    );
    try t.click_tag(ctx, "continue_edit_time");
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(Intent{ .continue_command = .edit_time }, app.intent);

    if (builtin.os.tag == .windows) return;
    const io = std.testing.io;
    var host: FakeHost = try .init(io);
    defer host.deinit(io);
    var client: Client = try .init(gpa, io, .{ .name = "cont-test", .timeout_ms = 10_000 });
    defer client.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try client.connect(host.path());
    var peer = try host.server.accept(io);
    defer peer.close(io);
    var writer = peer.writer(io, &.{});
    try writer.interface.writeAll(
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"item\":\"i_3\",\"queued\":false,\"seq\":3}}\n",
    );

    try link.perform(&app, &client, arena, .{ .id = "p_1" });
    try testing.expectEqualStrings("", app.composer.notice());
    var buf: [512]u8 = undefined;
    var reader = peer.reader(io, &buf);
    const req = (try reader.interface.takeDelimiter('\n')) orelse return error.NoRequest;
    try testing.expect(std.mem.find(u8, req, "\"method\":\"turn/start\"") != null);
    try testing.expect(std.mem.find(u8, req, "\"text\":\"/continue_at edit-time\"") != null);
    try testing.expectEqualStrings("user draft stays", app.composer.text());
}

test "held mail: a notice for a session that is not open shows when that session opens" {
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_sessions(&.{
        .{ .id = "s_owner", .title = "Owner", .status = .idle },
        .{ .id = "s_other", .title = "Other", .status = .idle },
    });
    try app.set_current("s_other");
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const event = try std.json.parseFromSliceLeaky(wire.Event, arena,
        \\{"session":"s_owner","seq":5,"type":"inbox.updated",
        \\ "data":{"count":1,"items":[{"id":"m1","from":"w1","text":"done","at":""}]}}
    , .{});
    _ = try link.apply(&app, arena, .{ .event = event });
    try app.set_current("s_owner");
    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 1600, .height = 600 }, 1));
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    try testing.expect(ctx.find_tag("status_held_continue") != null);
}

const TWO_OWNERS: []const wire.SessionSummary = &.{
    .{ .id = "s_one", .title = "One", .status = .idle, .held_mail = 1 },
    .{ .id = "s_two", .title = "Two", .status = .idle, .held_mail = 2 },
    .{ .id = "s_none", .title = "None", .status = .idle },
};

test "held mail: after a restart each owner shows only its own, and its row a named mark" {
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_sessions(TWO_OWNERS);
    try app.set_current("s_none");
    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 1600, .height = 600 }, 1));
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(null, ctx.find_tag("status_held_open"));
    try testing.expectEqual(null, ctx.find_tag("status_held_continue"));
    try testing.expect(ctx.find_tag("session_mail_0") != null);
    try testing.expect(ctx.find_tag("session_mail_1") != null);
    try testing.expectEqual(null, ctx.find_tag("session_mail_2"));
    try expect_status_named(ctx, &t, &app, "1 message waits", true);
    try expect_status_named(ctx, &t, &app, "2 messages wait", true);

    try app.set_current("s_two");
    _ = try t.settle(ctx, &app);
    try testing.expect(std.mem.find(u8, t.recorded(), "Continue · 2 waiting") != null);
    try app.set_current("s_one");
    _ = try t.settle(ctx, &app);
    try testing.expect(std.mem.find(u8, t.recorded(), "Continue · 1 waiting") != null);

    // Its runner gave the mail to the session: the mark of that session alone goes away.
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const event = try std.json.parseFromSliceLeaky(wire.Event, arena,
        \\{"session":"s_two","seq":5,"type":"inbox.updated","data":{"count":0,"items":[]}}
    , .{});
    try testing.expectEqual(.applied, try link.apply(&app, arena, .{ .event = event }));
    _ = try t.settle(ctx, &app);
    try testing.expect(ctx.find_tag("session_mail_0") != null);
    try testing.expectEqual(null, ctx.find_tag("session_mail_1"));
    try testing.expect(std.mem.find(u8, t.recorded(), "Continue · 1 waiting") != null);
    try expect_status_named(ctx, &t, &app, "2 messages wait", false);

    // A prompt released the mail of the open session; mail came for one that is not open (no seq).
    for ([_][]const u8{
        \\{"session":"s_one","seq":9,"type":"inbox.updated","data":{"count":0}}
        ,
        \\{"session":"s_none","type":"inbox.updated","data":{"count":1}}
        ,
    }) |line| {
        const next = try std.json.parseFromSliceLeaky(wire.Event, arena, line, .{});
        try testing.expectEqual(.applied, try link.apply(&app, arena, .{ .event = next }));
    }
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(null, ctx.find_tag("status_held_open"));
    try testing.expectEqual(null, ctx.find_tag("status_held_continue"));
    try testing.expectEqual(null, ctx.find_tag("session_mail_0"));
    try testing.expectEqual(null, ctx.find_tag("session_mail_1"));
    try testing.expect(ctx.find_tag("session_mail_2") != null);
}

fn expect_status_named(
    ctx: *titan.Context,
    t: *titan.testing.Testing,
    app: *App,
    name: []const u8,
    expected: bool,
) !void {
    const frame = try titan.renderer.run_frame(ctx, t, app);
    var tree = try titan.a11y.build(gpa, &frame);
    defer tree.deinit(gpa);
    const found = for (tree.nodes) |node| {
        if (node.role == .status and std.mem.eql(u8, tree.name_of(node), name)) break true;
    } else false;
    try testing.expectEqual(expected, found);
}

test "held mail: Open mail shows the message and sends nothing; a refused Continue keeps it" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_sessions(TWO_OWNERS);
    try app.set_current("s_one");
    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 1400, .height = 900 }, 1));
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    try t.click_tag(ctx, "status_held_open");
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(Intent.held_open, app.intent);

    const io = std.testing.io;
    var host: FakeHost = try .init(io);
    defer host.deinit(io);
    var client: Client = try .init(gpa, io, .{ .name = "held-open", .timeout_ms = 10_000 });
    defer client.deinit();
    try client.connect(host.path());
    client.served.insert(.@"inbox/list");
    var peer = try host.server.accept(io);
    defer peer.close(io);
    var writer = peer.writer(io, &.{});
    var buffer: [512]u8 = undefined;
    var reader = peer.reader(io, &buffer);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const listed = client.next_id;
    try link.perform(&app, &client, arena, .{ .id = "p_1" });
    const list = (try reader.interface.takeDelimiter('\n')) orelse return error.NoRequest;
    try testing.expect(std.mem.find(u8, list, "\"method\":\"inbox/list\"") != null);
    try testing.expect(std.mem.find(u8, list, "\"session\":\"s_one\"") != null);
    try writer.interface.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"count\":1," ++
        "\"items\":[{{\"id\":\"7\",\"from\":\"yw_1\",\"text\":\"The lane is merged.\"," ++
        "\"at\":\"\"}}]}}}}\n", .{listed});
    for (0..100) |_| {
        _ = try link.drain_async(&app, &client, arena, .{ .id = "p_1" });
        if (!client.has_async(.inbox_list)) break;
        const handle = client.wait_handle() orelse return error.NotConnected;
        _ = try ymir_client.Wake.wait_ready(handle, 1000);
    } else return error.Timeout;
    _ = try t.settle(ctx, &app);
    try testing.expect(std.mem.find(u8, t.recorded(), "The lane is merged.") != null);

    // To close it reads nothing: the next request is the turn that Continue starts.
    try t.click_tag(ctx, "held_mail_cancel");
    _ = try t.settle(ctx, &app);
    try testing.expect(!app.held_mail.open);
    try testing.expect(ctx.find_tag("status_held_open") != null);
    try testing.expect(ctx.find_tag("session_mail_0") != null);

    try t.click_tag(ctx, "status_held_open");
    _ = try t.settle(ctx, &app);
    app.intent = .none;
    try t.click_tag(ctx, "held_mail_continue");
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(Intent.held_continue, app.intent);
    try testing.expectEqual(null, ctx.find_tag("session_mail_0"));
    try writer.interface.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"error\":{{\"code\":-32000," ++
        "\"message\":\"busy\"}}}}\n", .{client.next_id});
    try link.perform(&app, &client, arena, .{ .id = "p_1" });
    const turn = (try reader.interface.takeDelimiter('\n')) orelse return error.NoRequest;
    try testing.expect(std.mem.find(u8, turn, "\"text\":\"/ymir-continue\"") != null);
    _ = try t.settle(ctx, &app);
    try testing.expect(ctx.find_tag("session_mail_0") != null);
    try testing.expect(ctx.find_tag("status_held_open") != null);
}

test "held mail: a refused Continue brings the notice back in a session with no row" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_current("s_old");
    app.status.set_held(2, &.{});
    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 1600, .height = 600 }, 1));
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    try t.click_tag(ctx, "status_held_continue");
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(null, ctx.find_tag("status_held_continue"));

    const io = std.testing.io;
    var host: FakeHost = try .init(io);
    defer host.deinit(io);
    var client: Client = try .init(gpa, io, .{ .name = "held-refused", .timeout_ms = 10_000 });
    defer client.deinit();
    try client.connect(host.path());
    var peer = try host.server.accept(io);
    defer peer.close(io);
    var writer = peer.writer(io, &.{});
    try writer.interface.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"error\":{{\"code\":-32000," ++
        "\"message\":\"busy\"}}}}\n", .{client.next_id});
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    try link.perform(&app, &client, arena_state.allocator(), .{ .id = "p_1" });
    _ = try t.settle(ctx, &app);
    try testing.expect(std.mem.find(u8, t.recorded(), "Continue · 2 waiting") != null);
}
