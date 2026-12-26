//! The app against a fake host that answers errors: a failed call shows as a notice and the
//! app goes on; only a lost link is an error of `link.perform`.

const std = @import("std");
const builtin = @import("builtin");
const titan = @import("titan");
const ymir_client = @import("ymir_client");
const app_file = @import("../app.zig");
const link = @import("link.zig");
const sidebar = @import("../layouts/sidebar/sidebar.zig");
const state_file = @import("../state/state.zig");
const queue_link = @import("../pages/chat/composer/queue_link.zig");
const subagent_tabs = @import("../pages/chat/subagents/subagent_tabs.zig");
const plugins_file = @import("../pages/settings/settings_plugins.zig");

const testing = std.testing;
const Client = ymir_client.Client;
const Testing = titan.testing.Testing;
const Context = titan.Context;
const App = app_file.App;

const TIMEOUT_MS: u32 = 10_000;

fn quiet_warnings() std.log.Level {
    const previous = testing.log_level;
    testing.log_level = .err;
    return previous;
}

test "link: a Context edit keeps the other members of the global object" {
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const original = try std.json.parseFromSliceLeaky(
        ymir_client.wire.Value,
        arena,
        "{\"at\":100000,\"keep\":30000,\"other\":true}",
        .{},
    );
    const edit = try link.edit_context(arena, original, .{ .limit = .at, .value = 150_000 });
    try testing.expectEqual(150_000, edit.object.get("at").?.integer);
    try testing.expectEqual(30_000, edit.object.get("keep").?.integer);
    try testing.expect(edit.object.get("other").?.bool);
    const reset = try link.edit_context(arena, edit, .{ .limit = .at, .value = null });
    try testing.expectEqual(null, reset.object.get("at"));
    try testing.expectEqual(30_000, reset.object.get("keep").?.integer);
    try testing.expect(reset.object.get("other").?.bool);
    const single = try link.edit_context(arena, .null, .{ .limit = .keep, .value = 30_000 });
    const empty = try link.edit_context(arena, single, .{ .limit = .keep, .value = null });
    try testing.expectEqual(.null, empty);
}

test "link: the thinking label source follows a settings read and a settings update" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var app: App = .init(testing.allocator);
    defer app.deinit();
    try app.set_current("s");
    const wire = ymir_client.wire;
    const read = try std.json.parseFromSliceLeaky(wire.SettingsReadResult, arena.allocator(),
        \\{"settings":[{"key":"thinking","scope":"project_shared","value":"high"}]}
    , .{});
    for (read.settings) |setting| app.take_setting(setting);
    try testing.expectEqual(wire.SettingLayer.project_shared, app.status.thinking_scope.?);
    const event = try std.json.parseFromSliceLeaky(wire.Event, arena.allocator(),
        \\{"session":"s","type":"settings.updated",
        \\ "data":{"scope":"session","key":"thinking","value":"medium","rev":2}}
    , .{});
    _ = try link.apply(&app, arena.allocator(), .{ .event = event });
    try testing.expectEqual(wire.SettingLayer.session, app.status.thinking_scope.?);
}

test "paste origin: native paste and field paste both submit a prompt" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    const gpa = testing.allocator;
    const wire = ymir_client.wire;
    var host = try FakeHost.init(io);
    defer host.deinit(io);
    var client = try Client.init(gpa, io, .{ .name = "paste-test", .timeout_ms = TIMEOUT_MS });
    defer client.deinit();
    try client.connect(host.path());
    var peer = try host.server.accept(io);
    defer peer.close(io);
    var writer = peer.writer(io, &.{});
    var storage: [4096]u8 = undefined;
    var reader = peer.reader(io, &storage);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_current("s_paste");
    app.focus = .composer;
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1400, .height = 900 }, 1));
    defer t.deinit();
    const example = "example punctuation";
    const breaks: [@import("../pages/chat/composer/mention.zig").PASTE_LINES_MIN]u8 = @splat('\n');
    const lines = "quoted example" ++ breaks;
    const Route = enum { native, menu, chip, replay };
    for ([_]Route{ .native, .menu, .chip, .replay }, 1..) |route, id| {
        _ = try t.settle(ctx, &app);
        switch (route) {
            .native => try t.paste(example),
            .menu => {
                try t.clipboard_set(example);
                const point = try Testing.center_of(ctx, "prompt");
                for ([_]titan.event.ButtonAction{ .press, .release }) |action| {
                    try t.push(.{ .mouse = .{
                        .button = .right,
                        .action = action,
                        .position = point,
                    } });
                }
                _ = try t.settle(ctx, &app);
                try t.click_tag(ctx, "field_paste");
            },
            .chip => try t.paste(lines),
            .replay => app.composer.set_text(example),
        }
        _ = try t.settle(ctx, &app);
        if (route == .chip) {
            try testing.expect(std.mem.find(u8, app.composer.text(), "Pasted") != null);
        }
        try t.press_key(.enter, .{});
        _ = try t.settle(ctx, &app);
        try testing.expectEqual(app_file.Intent{ .submit = .queue }, app.intent);
        try link.perform(&app, &client, arena.allocator(), .{ .id = "p" });
        const line = try take_request(&reader);
        try writer.interface.print(
            "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":" ++
                "{{\"item\":\"i\",\"seq\":1,\"queued\":false}}}}\n",
            .{id},
        );
        // The next prompt goes to the local queue while the start of this one has no reply.
        try testing.expect(try read_ready(&app, &client, arena.allocator(), .{ .id = "p" }));
        try testing.expectEqual(0, app.queues.turn_starts());
        const Request = struct { method: wire.Method, params: wire.TurnStartParams };
        const request = try std.json.parseFromSliceLeaky(Request, arena.allocator(), line, .{
            .ignore_unknown_fields = true,
        });
        try testing.expectEqual(wire.Method.@"turn/start", request.method);
        if (route == .chip) {
            try testing.expect(std.mem.find(u8, request.params.input.text, lines) != null);
        } else {
            try testing.expectEqualStrings(example, request.params.input.text);
        }
    }
}

/// The next request line that the client sent. A request that does not come is an error, not an
/// endless wait.
pub fn take_request(reader: *std.Io.net.Stream.Reader) ![]const u8 {
    const io = reader.io;
    const buffered = &reader.interface;
    const deadline = (std.Io.Timeout{
        .duration = .{ .raw = .fromMilliseconds(TIMEOUT_MS), .clock = .awake },
    }).toDeadline(io);
    // Each pass reads at least one byte into a buffer of a fixed size.
    while (std.mem.findScalar(u8, buffered.buffered(), '\n') == null) {
        if (buffered.bufferedLen() == buffered.buffer.len) return error.RequestTooLong;
        try buffered.rebase(buffered.bufferedLen() + 1);
        var vectors = [1][]u8{buffered.buffer[buffered.end..]};
        const result = io.operateTimeout(.{ .net_read = .{
            .socket_handle = reader.stream.socket.handle,
            .data = &vectors,
        } }, deadline) catch |err| switch (err) {
            error.Timeout => return error.RequestMissing,
            else => |rest| return rest,
        };
        const read = try result.net_read;
        if (read.data_len == 0) return error.EndOfStream;
        buffered.end += read.data_len;
    }
    return try buffered.takeDelimiter('\n') orelse error.EndOfStream;
}

/// A short unix socket in the test directory.
pub const FakeHost = struct {
    dir: testing.TmpDir,
    path_buffer: [64]u8,
    path_len: u8,
    server: std.Io.net.Server,

    pub fn init(io: std.Io) !FakeHost {
        var host: FakeHost = undefined;
        host.dir = testing.tmpDir(.{});
        errdefer host.dir.cleanup();
        const name = try std.mem.print(&host.path_buffer, "{s}/{s}/host", .{
            testing.TmpDir.parent_dir_path, &host.dir.sub_path,
        });
        host.path_len = @intCast(name.len);
        const address: std.Io.net.UnixAddress = try .init(name);
        host.server = try address.listen(io, .{});
        return host;
    }

    pub fn path(host: *const FakeHost) []const u8 {
        return host.path_buffer[0..host.path_len];
    }

    pub fn deinit(host: *FakeHost, io: std.Io) void {
        host.server.deinit(io);
        host.dir.cleanup();
    }
};

test "link: one read pass drains the ready messages within its time budget" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var host: FakeHost = try .init(io);
    defer host.deinit(io);
    var client: Client = try .init(gpa, io, .{ .name = "link-test", .timeout_ms = TIMEOUT_MS });
    defer client.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try client.connect(host.path());
    var peer = try host.server.accept(io);
    defer peer.close(io);
    // The events come before the initialize reply: the handshake queues all of them.
    var buffer: [4096]u8 = undefined;
    var writer = peer.writer(io, &buffer);
    const events = 300;
    for (0..events) |index| try writer.interface.print("{{\"jsonrpc\":\"2.0\"," ++
        "\"method\":\"event\",\"params\":{{\"session\":\"s_other\"," ++
        "\"type\":\"item.delta\",\"data\":{{" ++
        "\"item\":\"a1\",\"field\":\"text\",\"offset\":{d},\"text\":\"x\"}}}}}}\n", .{index});
    try writer.interface.writeAll("{\"jsonrpc\":\"2.0\",\"id\":1," ++
        "\"result\":{\"protocol_version\":1," ++
        "\"server_info\":{\"name\":\"ymir-server\",\"version\":\"0.1.0-dev\"}," ++
        "\"client\":{\"id\":\"c_1\",\"level\":\"drive\"}," ++
        "\"capabilities\":{\"methods\":[\"initialize\"]}}}\n");
    try writer.interface.flush();
    _ = try client.handshake(arena);
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_current("s_1");
    const start = std.Io.Timestamp.now(io, .awake);
    _ = try link.read_connected(&app, &client, arena, .{ .root = "/repo" });
    const elapsed_ms = start.untilNow(io, .awake).toMilliseconds();
    var left: u32 = 0;
    for (0..events) |_| {
        _ = try client.poll_message(arena) orelse break;
        left += 1;
    }
    // Only a pass that used its whole budget leaves messages; it reads 256 first.
    if (elapsed_ms < link.READ_BUDGET_MS) try testing.expectEqual(0, left);
    try testing.expect(left <= events - 256);
}

test "link: an error reply to project/sessions and to session/create is a notice; the app goes on" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const prev_log = quiet_warnings();
    defer testing.log_level = prev_log;
    const gpa = testing.allocator;
    const io = testing.io;
    var host: FakeHost = try .init(io);
    defer host.deinit(io);

    var client: Client = try .init(gpa, io, .{ .name = "link-test", .timeout_ms = TIMEOUT_MS });
    defer client.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try client.connect(host.path());
    var peer = try host.server.accept(io);
    var peer_open = true;
    defer if (peer_open) peer.close(io);
    // The replies to the first two requests wait in the socket before the client asks: a host
    // that does not serve project/sessions, and a session that another process writes.
    const replies = "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32601," ++
        "\"message\":\"project/sessions\",\"data\":{\"kind\":\"method_not_found\"}}}\n" ++
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"error\":{\"code\":-32000," ++
        "\"message\":\"session s_1 is busy\",\"data\":{\"kind\":\"busy\"}}}\n";
    const listed_failure = "project/sessions failed: project/sessions";
    const create_failure = "session/create failed: session s_1 is busy";
    var writer = peer.writer(io, &.{});
    try writer.interface.writeAll(replies);

    var app: App = .init(gpa);
    defer app.deinit();
    try link.start_sessions(&app, &client, arena, .{ .id = "p_1" });
    try testing.expectEqual(0, app.session_count());
    try testing.expectEqualStrings(listed_failure, app.composer.notice());

    // The screen starts and shows the notice.
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .cells(100, 16));
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    try testing.expect(std.mem.find(u8, t.recorded(), listed_failure) != null);

    // A user action whose call fails: a notice, no error.
    app.intent = .create;
    try link.perform(&app, &client, arena, .{ .id = "p_1" });
    try testing.expectEqualStrings(create_failure, app.composer.notice());
    _ = try t.settle(ctx, &app);
    try testing.expect(std.mem.find(u8, t.recorded(), create_failure) != null);

    // A lost link is the one error: the loop's relink follows.
    peer.close(io);
    peer_open = false;
    app.intent = .create;
    const lost = link.perform(&app, &client, arena, .{ .id = "p_1" });
    try testing.expect(lost == error.Closed or lost == error.NotConnected);
}

// no reference test: the reference GUI reads its env file in process
// (src/gui/app_providers.odin:286-309); git grep -n providers a0301b53d -- 'src/gui/*_test.odin'
// has no case for a page with no session.
test "link: Settings > Providers with no session asks the host for the project's list" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var host: FakeHost = try .init(io);
    defer host.deinit(io);

    var client: Client = try .init(gpa, io, .{ .name = "link-test", .timeout_ms = TIMEOUT_MS });
    defer client.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try client.connect(host.path());
    var peer = try host.server.accept(io);
    defer peer.close(io);
    const reply = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"providers\":[" ++
        "{\"id\":\"anthropic\",\"name\":\"Anthropic\",\"key_env\":\"ANTHROPIC_API_KEY\"," ++
        "\"key\":\"none\"}]," ++
        "\"env_file\":\"/state/env\"}}\n";
    var writer = peer.writer(io, &.{});
    try writer.interface.writeAll(reply);

    var app: App = .init(gpa);
    defer app.deinit();
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .cells(120, 40));
    defer t.deinit();
    app.settings_window.open_page(.providers);
    _ = try t.settle(ctx, &app);
    try testing.expect(app.current() == null);
    try link.perform(&app, &client, arena, .{ .id = "p_1" });
    var buffer: [4096]u8 = undefined;
    var reader = peer.reader(io, &buffer);
    const request = (try reader.interface.takeDelimiter('\n')).?;
    try testing.expect(std.mem.find(u8, request, "\"x-ymir/providers/list\"") != null);
    try testing.expect(std.mem.find(u8, request, "\"session\":\"\"") != null);
    try testing.expect(std.mem.find(u8, request, "\"project\":\"p_1\"") != null);
    _ = try t.settle(ctx, &app);
    try testing.expect(std.mem.find(u8, t.recorded(), "Anthropic") != null);
    try testing.expect(std.mem.find(u8, t.recorded(), "Connect") != null);
    try testing.expect(std.mem.find(u8, t.recorded(), "Open a main session") == null);
}

// The reference GUI runs plugin_host in process (src/gui/app_plugin_runtime.odin:147-213).
// Install, Trust and the switch follow the decision
// plugin-manager-ui-install-from-a-folder-or-file-enable-each-p.
// no reference test: git grep -n plugin a0301b53d -- 'src/gui/*_test.odin' has no Plugins page case
test "link: Settings > Plugins with no session lists, trusts and enables for the project" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var host: FakeHost = try .init(io);
    defer host.deinit(io);

    var client: Client = try .init(gpa, io, .{ .name = "link-test", .timeout_ms = TIMEOUT_MS });
    defer client.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try client.connect(host.path());
    var peer = try host.server.accept(io);
    defer peer.close(io);
    var writer = peer.writer(io, &.{});
    var buffer: [4096]u8 = undefined;
    var reader = peer.reader(io, &buffer);
    const head = "{\"jsonrpc\":\"2.0\",\"id\":";
    const item = "{\"value\":{\"generation\":0,\"plugins\":[{\"id\":\"claude-subscription\"," ++
        "\"version\":\"0.1.0\",\"runtime\":\"native\",\"roles\":\"server\",";
    const tail = "\"active\":false,\"error\":\"\"}]}}}\n";
    try writer.interface.writeAll(head ++ "1,\"result\":" ++ item ++
        "\"trusted\":false,\"enabled\":false," ++ tail);

    var app: App = .init(gpa);
    defer app.deinit();
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .cells(120, 40));
    defer t.deinit();
    app.settings_window.open_page(.plugins);
    _ = try t.settle(ctx, &app);
    try testing.expect(app.current() == null);
    // Each read below follows a call that the link made: the peer never waits for a request
    // that the page did not send.
    const wanted = &app.settings_window.plugins.wanted;
    try testing.expectEqual(@as(?plugins_file.Call, .list), wanted.*);
    try link.perform(&app, &client, arena, .{ .id = "p_1" });
    try testing.expect(app.settings_window.plugins.loaded);
    const listed = (try reader.interface.takeDelimiter('\n')).?;
    try testing.expect(std.mem.find(u8, listed, "\"x-ymir/plugin/inspect\"") != null);
    try testing.expect(std.mem.find(u8, listed, "\"session\":\"\"") != null);
    try testing.expect(std.mem.find(u8, listed, "\"project\":\"p_1\"") != null);
    _ = try t.settle(ctx, &app);
    try testing.expect(std.mem.find(u8, t.recorded(), "claude-subscription") != null);
    try testing.expect(std.mem.find(u8, t.recorded(), "0.1.0 · native · server · not trusted") !=
        null);
    try testing.expect(std.mem.find(u8, t.recorded(), "Open a main session") == null);

    // Trust is the user's click on the plugin's row.
    try writer.interface.writeAll(head ++ "2,\"result\":" ++ item ++
        "\"trusted\":true,\"enabled\":false," ++ tail);
    try t.click_tag(ctx, "plugin_trust");
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(@as(?plugins_file.Call, .{ .trust = 0 }), wanted.*);
    try link.perform(&app, &client, arena, .{ .id = "p_1" });
    try testing.expect(!app.settings_window.plugins.asked);
    const trusted = (try reader.interface.takeDelimiter('\n')).?;
    try testing.expect(std.mem.find(u8, trusted, "\"x-ymir/plugin/set\"") != null);
    try testing.expect(std.mem.find(u8, trusted, "\"action\":\"trust\"") != null);
    try testing.expect(std.mem.find(u8, trusted, "\"plugin\":\"claude-subscription\"") != null);
    try testing.expect(std.mem.find(u8, trusted, "\"project\":\"p_1\"") != null);
    _ = try t.settle(ctx, &app);
    try testing.expect(std.mem.find(u8, t.recorded(), "0.1.0 · native · server · disabled") !=
        null);

    // The switch enables it; Providers asks for its list again.
    app.palette.providers.loaded = true;
    try writer.interface.writeAll(head ++ "3,\"result\":" ++ item ++
        "\"trusted\":true,\"enabled\":true," ++ tail);
    try t.click_tag(ctx, "plugin_enable");
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(@as(?plugins_file.Call, .{ .enable = 0 }), wanted.*);
    try link.perform(&app, &client, arena, .{ .id = "p_1" });
    try testing.expect(!app.settings_window.plugins.asked);
    const enabled = (try reader.interface.takeDelimiter('\n')).?;
    try testing.expect(std.mem.find(u8, enabled, "\"action\":\"enable\"") != null);
    try testing.expect(!app.palette.providers.loaded);
    _ = try t.settle(ctx, &app);
    try testing.expect(std.mem.find(u8, t.recorded(), "0.1.0 · native · server · not active") !=
        null);
}

// no reference test: git grep -n -i -E 'plugin.*(global|scope)|(global|scope).*plugin'
// a0301b53d -- src in the reference repo finds none.
test "link: Settings > Plugins sends the chosen scope with trust, enable and disable only" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var host: FakeHost = try .init(io);
    defer host.deinit(io);

    var client: Client = try .init(gpa, io, .{ .name = "link-test", .timeout_ms = TIMEOUT_MS });
    defer client.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try client.connect(host.path());
    var peer = try host.server.accept(io);
    defer peer.close(io);
    var writer = peer.writer(io, &.{});
    var buffer: [4096]u8 = undefined;
    var reader = peer.reader(io, &buffer);
    const head = "{\"jsonrpc\":\"2.0\",\"id\":";
    const item = "{\"value\":{\"generation\":0,\"plugins\":[{\"id\":\"claude-subscription\"," ++
        "\"version\":\"0.1.0\",\"runtime\":\"native\",\"roles\":\"server\",";
    const tail = "\"active\":false,\"error\":\"\"}]}}}\n";
    const untrusted = "\"trusted\":false,\"enabled\":false,";
    const trusted = "\"trusted\":true,\"enabled\":false,";
    const enabled = "\"trusted\":true,\"enabled\":true,";
    try writer.interface.writeAll(head ++ "1,\"result\":" ++ item ++ untrusted ++ tail);

    var app: App = .init(gpa);
    defer app.deinit();
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .cells(120, 40));
    defer t.deinit();
    app.settings_window.open_page(.plugins);
    _ = try t.settle(ctx, &app);
    try link.perform(&app, &client, arena, .{ .id = "p_1" });
    const listed = (try reader.interface.takeDelimiter('\n')).?;
    try testing.expect(std.mem.find(u8, listed, "\"x-ymir/plugin/inspect\"") != null);
    try testing.expect(std.mem.find(u8, listed, "\"scope\"") == null);
    _ = try t.settle(ctx, &app);
    const page = &app.settings_window.plugins;
    try testing.expectEqual(.project, page.scope);
    const scope_box = ctx.box_of(ctx.find_tag("plugins_scope") orelse
        return error.TagNotFound) orelse return error.TagNotFound;

    // "All projects", the first segment: the trust is global.
    try t.click(.{ .x = scope_box.x + 1, .y = scope_box.y + scope_box.height / 2 });
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(.global, page.scope);
    try writer.interface.writeAll(head ++ "2,\"result\":" ++ item ++ trusted ++ tail);
    try t.click_tag(ctx, "plugin_trust");
    _ = try t.settle(ctx, &app);
    try link.perform(&app, &client, arena, .{ .id = "p_1" });
    const trust = (try reader.interface.takeDelimiter('\n')).?;
    try testing.expect(std.mem.find(u8, trust, "\"action\":\"trust\"") != null);
    try testing.expect(std.mem.find(u8, trust, "\"scope\":\"global\"") != null);
    _ = try t.settle(ctx, &app);

    // The enable keeps the choice.
    try writer.interface.writeAll(head ++ "3,\"result\":" ++ item ++ enabled ++ tail);
    try t.click_tag(ctx, "plugin_enable");
    _ = try t.settle(ctx, &app);
    try link.perform(&app, &client, arena, .{ .id = "p_1" });
    const enable = (try reader.interface.takeDelimiter('\n')).?;
    try testing.expect(std.mem.find(u8, enable, "\"action\":\"enable\"") != null);
    try testing.expect(std.mem.find(u8, enable, "\"scope\":\"global\"") != null);
    _ = try t.settle(ctx, &app);

    // An install is never global, also with "All projects" chosen.
    try writer.interface.writeAll(head ++ "4,\"result\":" ++ item ++ enabled ++ tail);
    page.chosen("/opt/plugins/claude-subscription");
    try link.perform(&app, &client, arena, .{ .id = "p_1" });
    const install = (try reader.interface.takeDelimiter('\n')).?;
    try testing.expect(std.mem.find(u8, install, "\"action\":\"install\"") != null);
    try testing.expect(std.mem.find(u8, install, "\"scope\":\"global\"") == null);
    _ = try t.settle(ctx, &app);

    // "This project", the last segment: the disable is the project's.
    try t.click(.{
        .x = scope_box.x + scope_box.width - 2,
        .y = scope_box.y + scope_box.height / 2,
    });
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(.project, page.scope);
    try writer.interface.writeAll(head ++ "5,\"result\":" ++ item ++ trusted ++ tail);
    try t.click_tag(ctx, "plugin_enable");
    _ = try t.settle(ctx, &app);
    try link.perform(&app, &client, arena, .{ .id = "p_1" });
    const disable = (try reader.interface.takeDelimiter('\n')).?;
    try testing.expect(std.mem.find(u8, disable, "\"action\":\"disable\"") != null);
    try testing.expect(std.mem.find(u8, disable, "\"scope\":\"global\"") == null);
}

test "link: a host that does not list project/sessions or settings/read gets neither; a new session is listed" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const prev_log = quiet_warnings();
    defer testing.log_level = prev_log;
    const gpa = testing.allocator;
    const io = testing.io;
    var host: FakeHost = try .init(io);
    defer host.deinit(io);
    var client: Client = try .init(gpa, io, .{ .name = "link-test", .timeout_ms = TIMEOUT_MS });
    defer client.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try client.connect(host.path());
    var peer = try host.server.accept(io);
    defer peer.close(io);
    // initialize with a short method list and another build; session/create; a subscribe that
    // the session's runner refuses.
    const replies = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocol_version\":1," ++
        "\"server_info\":" ++
        "{\"name\":\"ymir-server\",\"version\":\"0.1.0-dev\"," ++
        "\"build\":\"ccc640b3188f07cb\"}," ++
        "\"client\":{\"id\":\"c_1\",\"level\":\"drive\"}," ++
        "\"capabilities\":{\"methods\":[\"initialize\"," ++
        "\"session/create\",\"session/subscribe\",\"x-other/method\"]}}}\n" ++
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"session\":\"s_1\"}}\n" ++
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"error\":{\"code\":-32000," ++
        "\"message\":\"the session is held by another runner\"}}\n";
    var writer = peer.writer(io, &.{});
    try writer.interface.writeAll(replies);

    const hello = try client.handshake(arena);
    try testing.expect(client.serves(.@"session/create"));
    try testing.expect(!client.serves(.@"project/sessions"));
    try testing.expect(!client.serves(.@"settings/read"));

    var app: App = .init(gpa);
    defer app.deinit();
    link.host_notice(&app, hello.server_info, ymir_client.client.BUILD_ID);
    try testing.expectEqualStrings(
        "host: ymir-server 0.1.0-dev, build ccc640b3188f; this client: build " ++
            ymir_client.client.BUILD_ID,
        app.composer.notice(),
    );
    // The build the caller names is the client's: the same build gives no notice.
    app.composer.clear_notice();
    link.host_notice(&app, hello.server_info, "ccc640b3188f07cb");
    try testing.expectEqualStrings("", app.composer.notice());
    try link.start_sessions(&app, &client, arena, .{ .id = "p_1" });
    try testing.expectEqual(0, app.session_count());

    app.intent = .create;
    try link.perform(&app, &client, arena, .{ .id = "p_1" });
    try testing.expectEqual(1, app.session_count());
    try testing.expectEqualStrings("s_1", app.session_id(0));
    const subscribe_failure = "session/subscribe failed: the session is held by another runner";
    try testing.expectEqualStrings(subscribe_failure, app.composer.notice());

    // A call of a method the host does not list fails as the host would answer, and sends nothing.
    const not_served = client.call(arena, .@"settings/read", .{ .session = "s_1" });
    try testing.expectError(error.Remote, not_served);
    try testing.expectEqual(ymir_client.wire.ErrorKind.method_not_found, client.last_error.kind.?);

    // The host read only initialize, initialized, session/create and session/subscribe.
    client.close_link();
    var read_buffer: [4096]u8 = undefined;
    var reader = peer.reader(io, &read_buffer);
    const methods = [_][]const u8{
        "\"initialize\"",
        "\"initialized\"",
        "\"session/create\"",
        "\"session/subscribe\"",
    };
    for (methods) |method| {
        const line = (try reader.interface.takeDelimiter('\n')) orelse
            return error.TestUnexpectedResult;
        try testing.expect(std.mem.find(u8, line, method) != null);
    }
    try testing.expectEqual(null, try reader.interface.takeDelimiter('\n'));
}

test "subagent objective: session/read display title wins over the session name and plan step" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var host: FakeHost = try .init(testing.io);
    defer host.deinit(testing.io);
    var client: Client = try .init(gpa, testing.io, .{
        .name = "subagent-title",
        .timeout_ms = TIMEOUT_MS,
    });
    defer client.deinit();
    try client.connect(host.path());
    const peer = try host.server.accept(testing.io);
    defer peer.close(testing.io);
    var writer = peer.writer(testing.io, &.{});
    try writer.interface.writeAll(
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"last_seq\":0,\"snapshot\":{" ++
            "\"snapshot_seq\":0,\"session\":{\"id\":\"w\",\"title\":\"Run name\"," ++
            "\"status\":\"running\",\"last_seq\":0}," ++
            "\"settings\":[{\"key\":\"x-ymir/state\"," ++
            "\"value\":{\"display_title\":\"Check the parser\"}}],\"items\":[]}}}\n",
    );
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_current("root");
    const subagent: ymir_client.wire.SubagentInfo = .{
        .session = "w",
        .state = "running",
        .plan = 8,
        .step = 3,
    };
    try app.subagents.update(subagent);
    app.open_subagent(0);
    try link.perform(&app, &client, arena.allocator(), .{ .id = "project" });
    try settle_async_kind(&app, &client, arena.allocator(), .{ .id = "project" }, .session_subscribe);
    try testing.expectEqualStrings("", app.composer.notice());
    try testing.expectEqualStrings("root", app.current().?);
    try testing.expectEqualStrings("Check the parser", app.subagent_tab_label(0));
    const roster: []const ymir_client.wire.SubagentInfo =
        &.{ .{ .session = "w2", .state = "done" }, subagent };
    try testing.expect(!app.subagents.load(roster, &.{}));
    try testing.expectEqualStrings("Check the parser", app.subagent_tab_label(0));
}

test "subagent objective: invalid display titles leave the updated session name before the plan" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    var app: App = .init(testing.allocator);
    defer app.deinit();
    try app.set_current("root");
    try app.subagents.update(.{ .session = "w", .state = "running", .plan = 3, .step = 1 });
    var event: ymir_client.wire.Event = .{
        .session = "w",
        .type = .@"session.updated",
        .data = try std.json.parseFromSliceLeaky(
            ymir_client.wire.Value,
            scratch,
            "{\"title\":\"Review\"}",
            .{},
        ),
    };
    try testing.expectEqual(.applied, try link.apply(&app, scratch, .{ .event = event }));
    event.type = .@"settings.updated";
    const prefix = "{\"scope\":\"session\",\"key\":\"x-ymir/state\",\"value\":{\"display_title\":";
    for ([_][]const u8{
        "42",
        "\"bad\\u202eorder\"",
        "\"bad\\u2028line\"",
        "\"bad\\nline\"",
    }) |field| {
        const valid = prefix ++ "\"Display\"}}";
        event.data = try std.json.parseFromSliceLeaky(ymir_client.wire.Value, scratch, valid, .{});
        _ = try link.apply(&app, scratch, .{ .event = event });
        try testing.expectEqualStrings("Display", app.subagent_label(0));
        const invalid = try std.mem.concat(scratch, u8, &.{ prefix, field, "}}" });
        event.data = try std.json.parseFromSliceLeaky(
            ymir_client.wire.Value,
            scratch,
            invalid,
            .{},
        );
        _ = try link.apply(&app, scratch, .{ .event = event });
        try testing.expectEqualStrings("Review", app.subagent_label(0));
    }
}

test "subagent objective: positive plan and step supply the label on the wire event" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var app: App = .init(testing.allocator);
    defer app.deinit();
    try app.set_current("root");
    const msg = (try ymir_client.client.decode_message(
        arena.allocator(),
        "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{" ++
            "\"session\":\"root\",\"type\":\"subagent.updated\"," ++
            "\"data\":{\"session\":\"w\",\"state\":\"running\",\"plan\":7,\"step\":2}}}",
    )).?;
    try testing.expectEqual(.applied, try link.apply(&app, arena.allocator(), msg));
    try testing.expectEqualStrings("P7 step 2", app.subagent_label(0));
}

test "subagent objective: a missing name and incomplete plan never show the task or run ID" {
    var app: App = .init(testing.allocator);
    defer app.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const subagent = try std.json.parseFromSliceLeaky(
        ymir_client.wire.SubagentInfo,
        arena.allocator(),
        "{\"session\":\"yw_one\",\"state\":\"queued\",\"plan\":1," ++
            "\"task\":\"Do not display this brief\"}",
        .{ .ignore_unknown_fields = true },
    );
    try app.subagents.update(subagent);
    try testing.expectEqualStrings("Unnamed subagent", app.subagent_label(0));
    try app.subagents.update(.{ .session = "yw_one", .state = "done", .step = 3 });
    try testing.expectEqualStrings("Unnamed subagent", app.subagent_label(0));
}

test "model tools: the link edits the global map and keeps local state on refusal" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    const gpa = testing.allocator;
    const wire = ymir_client.wire;
    const Model = @import("../state/model_tools.zig").Model;
    var host: FakeHost = try .init(io);
    defer host.deinit(io);
    var client: Client = try .init(gpa, io, .{ .name = "tools-test", .timeout_ms = TIMEOUT_MS });
    defer client.deinit();
    var memory: std.heap.ArenaAllocator = .init(gpa);
    defer memory.deinit();
    const arena = memory.allocator();
    try client.connect(host.path());
    const peer = try host.server.accept(io);
    defer peer.close(io);
    var writer = peer.writer(io, &.{});
    var buffer: [4096]u8 = undefined;
    var reader = peer.reader(io, &buffer);
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_current("s_1");
    const tools = &app.palette.model_tools;
    tools.supported = true;
    tools.ready = true;
    const target = Model.parse("fake/target").?;
    const read_prefix = "\"result\":{\"settings\":[{\"key\":\"tools_mode_models\"," ++
        "\"scope\":\"global\",\"value\":";
    const read_value = "{\"fake/other\":\"codemode\"}}]}}\n";
    const okay = "\"result\":{\"rev\":1,\"seq\":2}}\n";
    const refused = "\"error\":{\"code\":-32000,\"message\":\"Cannot write settings\"}}\n";
    for ([_]bool{ true, false }) |saved| {
        try writer.interface.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},{s}{s}", .{
            client.next_id, read_prefix, read_value,
        });
        try writer.interface.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},{s}", .{
            client.next_id + 1, if (saved) okay else refused,
        });
        try writer.interface.flush();
        app.intent = .{ .write_setting = .{ .model_tools = .{ .model = .{
            .target = target,
            .mode = if (saved) .all else null,
        } } } };
        try link.perform(&app, &client, arena, .{ .id = "p" });
        const read = try std.json.parseFromSliceLeaky(struct {
            method: wire.Method,
            params: wire.SettingsReadParams,
        }, arena, (try reader.interface.takeDelimiter('\n')).?, .{ .ignore_unknown_fields = true });
        try testing.expectEqual(.@"settings/read", read.method);
        try testing.expectEqual(.global, read.params.scope.?);
        try testing.expectEqual(1, read.params.keys.len);
        try testing.expectEqualStrings("tools_mode_models", read.params.keys[0]);
        const write = try std.json.parseFromSliceLeaky(struct {
            method: wire.Method,
            params: wire.SettingsWriteParams,
        }, arena, (try reader.interface.takeDelimiter('\n')).?, .{ .ignore_unknown_fields = true });
        try testing.expectEqual(.@"settings/write", write.method);
        try testing.expectEqual(.global, write.params.scope);
        try testing.expectEqualStrings("tools_mode_models", write.params.key.?);
        const rows = write.params.value.?.object;
        try testing.expectEqualStrings("codemode", rows.get("fake/other").?.string);
        if (saved) {
            try testing.expectEqualStrings("all", rows.get("fake/target").?.string);
        } else {
            try testing.expectEqual(null, rows.get("fake/target"));
            try testing.expect(std.mem.find(u8, app.composer.notice(), "Cannot write") != null);
        }
        try testing.expectEqual(.all, tools.mode(target.name()).?);
        try testing.expectEqual(.codemode, tools.mode("fake/other").?);
    }
}

test "queue controls: the active composer sends the selected turn mode" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    const gpa = testing.allocator;
    var host = try FakeHost.init(io);
    defer host.deinit(io);
    var client: Client = try .init(gpa, io, .{ .name = "queue-test", .timeout_ms = TIMEOUT_MS });
    defer client.deinit();
    var memory: std.heap.ArenaAllocator = .init(gpa);
    defer memory.deinit();
    const arena = memory.allocator();
    try client.connect(host.path());
    var peer = try host.server.accept(io);
    defer peer.close(io);
    var writer = peer.writer(io, &.{});
    var buffer: [4096]u8 = undefined;
    var reader = peer.reader(io, &buffer);
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_current("s_1");
    app.timeline.turn_status = .running;
    app.focus = .composer;
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1400, .height = 900 }, 1));
    defer t.deinit();
    for (0..4) |i| {
        app.composer.set_text("check this");
        _ = try t.settle(ctx, &app);
        const mods: titan.event.Modifiers = .{ .super = i % 2 == 0 };
        if (i < 2) {
            try t.press_key(.enter, mods);
        } else {
            const point = try Testing.center_of(ctx, "send");
            for ([_]titan.event.ButtonAction{ .press, .release }) |action| {
                try t.push(.{ .mouse = .{
                    .position = point,
                    .action = action,
                    .button = .left,
                    .mods = mods,
                } });
            }
        }
        _ = try t.settle(ctx, &app);
        if (!mods.super) {
            const before = client.next_id;
            try link.perform(&app, &client, arena, .{ .id = "p" });
            try testing.expectEqual(before, client.next_id);
            try testing.expectEqualStrings("check this", app.local_queue().?.text(0));
            continue;
        }
        try writer.interface.print(
            "{{\"jsonrpc\":\"2.0\",\"id\":{d}," ++
                "\"result\":{{\"item\":\"u\",\"queued\":true,\"seq\":1}}}}\n",
            .{client.next_id},
        );
        try writer.interface.flush();
        try link.perform(&app, &client, arena, .{ .id = "p" });
        try testing.expectEqualStrings("", app.composer.text());
        const line = (try reader.interface.takeDelimiter('\n')).?;
        const request = try std.json.parseFromSliceLeaky(struct {
            method: ymir_client.wire.Method,
            params: ymir_client.wire.TurnStartParams,
        }, arena, line, .{ .ignore_unknown_fields = true });
        try testing.expectEqual(.@"turn/start", request.method);
        try testing.expectEqualStrings("check this", request.params.input.text);
        try testing.expectEqualStrings("s_1", request.params.session);
        try testing.expectEqual(.steer, request.params.mode.?);
    }
    _ = try t.settle(ctx, &app);
    try t.press_key(.enter, .{ .super = true });
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(.none, app.take_intent());
}

// no reference test: git grep -n -i -E 'wtab_pin|pinned|wtab_preview' a0301b53d --
//   'src/gui/*_test.odin'
test "subagent tabs: snapshot, preview, pin, resync and close follow session ids" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const snap = try std.json.parseFromSliceLeaky(ymir_client.wire.Snapshot, arena.allocator(),
        \\{"session":{"id":"s_1","status":"idle","last_seq":5},"snapshot_seq":5,
        \\ "subagents":[{"session":"w_a","state":"running"},{"session":"w_b","state":"queued"}]}
    , .{});
    var app: App = .init(testing.allocator);
    defer app.deinit();
    try app.set_current(snap.session.id);
    try testing.expect(!app.subagents.load(snap.subagents, &.{}));
    try testing.expectEqual(2, app.subagent_count());
    try testing.expectEqual(0, app.subagent_tab_count());
    app.open_subagent(0);
    app.open_subagent(1);
    try testing.expectEqual(1, app.subagent_tab_count());
    try testing.expectEqualStrings("w_b", app.subagent_tab_id(0));
    app.toggle_subagent_tab_pin(0);
    app.open_subagent(0);
    try testing.expectEqual(2, app.subagent_tab_count());
    try testing.expectEqual(1, app.active_subagent_tab());
    app.activate_subagent_tab(null);
    try testing.expectEqual(null, app.active_subagent_tab());
    // Leaving the unpinned w_a tab closes it (user decision 2026-12-02).
    try testing.expectEqual(1, app.subagent_tab_count());
    app.activate_subagent_tab(0);
    try testing.expect(!app.subagents.load(&.{ snap.subagents[1], snap.subagents[0] }, &.{}));
    try testing.expect(app.subagent_tab_pinned(0));
    try testing.expectEqualStrings("w_b", app.subagent_tab_id(app.active_subagent_tab().?));
    app.close_subagent_tab(0);
    try testing.expectEqual(null, app.active_subagent_tab());
    try testing.expectEqual(0, app.subagent_tab_count());
    app.open_subagent(1);
    try testing.expectEqualStrings("w_a", app.subagent_tab_id(0));
    try testing.expectEqualStrings("Unnamed subagent", app.subagent_tab_label(0));
    try app.set_current("s_2");
    try testing.expectEqual(0, app.subagent_tab_count());
    try testing.expectEqual(0, app.subagent_count());
    const capacity = @import("../pages/chat/subagents/subagent_tabs.zig").SUBAGENTS_MAX;
    const subagents = try testing.allocator.alloc(ymir_client.wire.SubagentInfo, capacity + 1);
    defer testing.allocator.free(subagents);
    const ids = try testing.allocator.alloc([16]u8, subagents.len);
    defer testing.allocator.free(ids);
    for (subagents, ids, 0..) |*subagent, *bytes, i| {
        subagent.* = .{ .session = try std.mem.print(bytes, "w_{d}", .{i}), .state = "done" };
    }
    try testing.expect(app.subagents.load(subagents, &.{}));
    try testing.expectEqual(capacity, app.subagent_count());
    try testing.expectEqualStrings("w_1", app.subagents.session_id(0));
    try testing.expectEqualStrings("s_2", app.current().?);
}

// no reference test: git grep -n -i -E 'wbar|bar_bottom|subagent_bar' a0301b53d --
//   'src/gui/*_test.odin'
test "subagent tabs: the bar changes ends without changing content and Back restores Main" {
    var app: App = .init(testing.allocator);
    defer app.deinit();
    try app.set_current("root");
    try app.subagents.update(.{ .session = "subagent_1", .state = "running" });
    app.open_subagent(0);
    const ctx = try Context.create(testing.allocator, .{});
    defer ctx.destroy(testing.allocator);
    var t: Testing = .init(testing.allocator, .pixels(.{ .width = 1400, .height = 900 }, 1));
    defer t.deinit();
    var top_y: f32 = 0;
    for ([_]bool{ false, true }) |bottom| {
        app.take_setting(.{ .key = "subagent_bar_bottom", .value = .{ .bool = bottom } });
        _ = try t.settle(ctx, &app);
        const title = ctx.box_of(ctx.find_tag("subagent_bar_title").?).?;
        const back = ctx.box_of(ctx.find_tag("subagent_bar_back").?).?;
        const card = ctx.box_of(ctx.find_tag("center_card").?).?;
        try testing.expectApproxEqAbs(card.center().x, title.center().x, 1);
        try testing.expectApproxEqAbs(back.center().y, title.center().y, 1);
        try testing.expect(ctx.find_tag("prompt") == null);
        if (bottom) try testing.expect(title.center().y > card.center().y and title.y > top_y);
        if (!bottom) top_y = title.y;
    }
    try t.click_tag(ctx, "subagent_bar_back");
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(null, app.active_subagent_tab());
    // Back closes the unpinned tab (user decision 2026-12-02).
    try testing.expectEqual(0, app.subagent_tab_count());
    try testing.expect(ctx.find_tag("prompt") != null);
}

test "subagent bar: Back to main keeps padding, pane inset, and stays whole when narrow" {
    const long_title = "Long subagent title that overflows a narrow pane";
    for ([_]f32{ 1, 2 }) |scale| {
        const cases = [_]struct { width: f32, narrow: bool }{
            .{ .width = 1400, .narrow = false },
            .{ .width = 280 + 80 * scale, .narrow = true },
        };
        for (cases) |c| {
            var app: App = .init(testing.allocator);
            defer app.deinit();
            try app.set_current("root");
            try app.subagents.update(.{
                .session = "subagent_1",
                .name = long_title,
                .state = "running",
                .activity = "thinking",
            });
            app.open_subagent(0);
            const ctx = try Context.create(testing.allocator, .{});
            defer ctx.destroy(testing.allocator);
            var t: Testing = .init(
                testing.allocator,
                .pixels(.{ .width = c.width, .height = 900 }, scale),
            );
            defer t.deinit();
            _ = try t.settle(ctx, &app);

            const card = ctx.box_of(ctx.find_tag("center_card").?).?;
            const back = ctx.box_of(ctx.find_tag("subagent_bar_back").?).?;
            const title = ctx.box_of(ctx.find_tag("subagent_bar_title").?).?;
            const planner = ctx.box_of(ctx.find_tag("subagent_planner").?).?;

            var label_box: ?titan.metrics.Rect = null;
            for (ctx.commands.items) |cmd| {
                if (cmd.z != 0) continue;
                switch (cmd.kind) {
                    .text => |txt| {
                        if (std.mem.eql(u8, ctx.event_text(txt.text), "Back to main")) {
                            label_box = cmd.box;
                        }
                    },
                    else => {},
                }
            }
            const ink = label_box orelse return error.MissingBackLabel;
            const pad = ctx.metrics.gap(.lg);
            const pane_inset = ctx.metrics.gap(.toolbar_pad) + ctx.metrics.gap(.sm);

            // Label ink keeps the kit button padding token on both sides.
            try testing.expect(ink.x - back.x >= pad - 0.01);
            try testing.expect((back.x + back.width) - (ink.x + ink.width) >= pad - 0.01);
            try testing.expect(back.width >= ink.width + 2 * pad - 0.01);
            // The whole button box stays inside the pane minus the inset.
            try testing.expect(back.x + back.width <= card.x + card.width - pane_inset + 0.01);
            if (c.narrow) {
                // Narrow pane keeps the button whole and clips the title first.
                try testing.expect(title.x >= planner.x + planner.width - 0.01);
                try testing.expect(title.x + title.width <= back.x + 0.01);
                try testing.expect(title.width < t.measure_text(.ui, long_title).width);
                var clipped_title = false;
                for (ctx.commands.items) |cmd| {
                    if (cmd.z != 0) continue;
                    switch (cmd.kind) {
                        .text => |txt| {
                            const bytes = ctx.event_text(txt.text);
                            if (title.contains(cmd.box.center()) and
                                std.mem.endsWith(u8, bytes, "…") and
                                bytes.len < long_title.len)
                            {
                                clipped_title = true;
                            }
                        },
                        else => {},
                    }
                }
                try testing.expect(clipped_title);
            }
        }
    }
}

// reference: src/gui/app_subagent_activity_test.odin:224-265 (draw_subagent_status_row: usage
// left in the order ctx, tokens, cost with its hover; the phase centered; the model right with
// its hover) and src/gui/app_center.odin:124-126 (the row where the composer would be).
test "subagent status row: a subagent tab ends in the read-only status row, with no empty box" {
    for ([_]f32{ 1, 2 }) |scale| {
        var app: App = .init(testing.allocator);
        defer app.deinit();
        try app.set_current("root");
        try app.subagents.update(.{
            .session = "subagent_1",
            .state = "running",
            .activity = "thinking",
            .model = "anthropic/claude-sonnet-4-6",
            .usage = .{ .input = 1234567, .output = 987654, .cost = 12.3456 },
        });
        app.subagents.meta[0].ctx_tokens = 55555;
        app.subagents.meta[0].ctx_window = 200000;
        app.subagents.meta[0].thinking.set("high");
        app.open_subagent(0);
        const ctx = try Context.create(testing.allocator, .{});
        defer ctx.destroy(testing.allocator);
        const size: titan.metrics.Size = .{ .width = 1400, .height = 900 };
        var t: Testing = .init(testing.allocator, .pixels(size, scale));
        defer t.deinit();
        _ = try t.settle(ctx, &app);
        try testing.expect(ctx.find_tag("prompt") == null);
        try testing.expect(ctx.find_tag("prompt_card") == null);
        const card = ctx.box_of(ctx.find_tag("center_card").?).?;
        const timeline = ctx.box_of(ctx.find_tag("timeline") orelse
            return error.MissingTimeline).?;
        const row = ctx.box_of(ctx.find_tag("subagent_status") orelse
            return error.MissingStatusRow).?;
        const usage = ctx.box_of(ctx.find_tag("subagent_status_usage").?).?;
        const activity = ctx.box_of(ctx.find_tag("subagent_status_activity").?).?;
        const model = ctx.box_of(ctx.find_tag("subagent_status_model").?).?;
        // The row sits at the bottom, under the timeline, inside the card.
        try testing.expect(timeline.y + timeline.height <= row.y + 0.5);
        try testing.expect(row.y + row.height <= card.y + card.height + 0.5);
        try testing.expect(card.y + card.height - (row.y + row.height) <= 12 * scale);
        try testing.expect(usage.x + usage.width <= activity.x + 0.5);
        try testing.expect(activity.x + activity.width <= model.x + 0.5);
        try testing.expectApproxEqAbs(row.center().x, activity.center().x, scale);
        // No empty box: nothing is drawn between the timeline and the card's bottom but the row.
        var ctx_x: ?f32 = null;
        var input_x: ?f32 = null;
        var output_x: ?f32 = null;
        var cost_x: ?f32 = null;
        var phase = false;
        for (ctx.commands.items) |cmd| {
            if (cmd.z != 0) continue;
            const below = cmd.box.y >= timeline.y + timeline.height - 0.5 and
                cmd.box.y < card.y + card.height and
                cmd.box.x >= card.x and cmd.box.x < card.x + card.width;
            switch (cmd.kind) {
                .border, .rectangle => if (below) return error.EmptyBox,
                .text => |text| {
                    const bytes = ctx.event_text(text.text);
                    if (std.mem.eql(u8, bytes, "28% · 55k/200k")) ctx_x = cmd.box.x;
                    if (std.mem.eql(u8, bytes, "↑1.2M")) input_x = cmd.box.x;
                    if (std.mem.eql(u8, bytes, "↓987k")) output_x = cmd.box.x;
                    if (std.mem.eql(u8, bytes, "$12.35")) cost_x = cmd.box.x;
                    if (std.mem.eql(u8, bytes, "Thinking") and row.contains(cmd.box.center()))
                        phase = true;
                },
                else => {},
            }
        }
        try testing.expect(phase);
        try testing.expect(ctx_x.? < input_x.? and input_x.? < output_x.?);
        try testing.expect(output_x.? < cost_x.?);
        // The hovers: the usage's numbers, then the model and its thinking level.
        try t.move_to(ctx, "subagent_status_usage");
        _ = try t.settle(ctx, &app);
        t.clock_ms += 500;
        _ = try t.settle(ctx, &app);
        const usage_tip = ctx.tooltip_request orelse return error.MissingTooltip;
        try testing.expectEqualStrings("Context: 55555 / 200000\nTokens: 2222221\n" ++
            "Input: 1234567 · Output: 987654\n" ++
            "Answer cost: reported $12.35 (excludes summaries and keepwarm)", ctx.event_text(
            usage_tip.text,
        ));
        try t.move_to(ctx, "subagent_status_model");
        _ = try t.settle(ctx, &app);
        t.clock_ms += 500;
        _ = try t.settle(ctx, &app);
        const model_tip = ctx.tooltip_request orelse return error.MissingTooltip;
        try testing.expectEqualStrings("claude-sonnet-4-6 · high", ctx.event_text(model_tip.text));
    }
}

test "subagent footer draws live subagent facts from the host" {
    var app: App = .init(testing.allocator);
    defer app.deinit();
    try app.set_current("root");
    const ctx = try Context.create(testing.allocator, .{});
    defer ctx.destroy(testing.allocator);
    var t: Testing = .init(testing.allocator, .pixels(.{ .width = 1400, .height = 900 }, 1));
    defer t.deinit();
    var subagent: ymir_client.wire.SubagentInfo = .{
        .session = "yw_live",
        .agent = "subagent",
        .state = "running",
        .phase = "running",
        .reason = "working",
        .model = "gpt-6.2-astra",
        .running_tool = .{ .call = "check", .since_ms = 1000 },
    };
    try app.subagents.update(subagent);
    app.open_subagent(0);
    // Older hosts send the running tool but omit the optional activity field.
    const activities = [_][]const u8{ "", "requesting", "thinking", "writing", "tool" };
    const labels = [_][]const u8{ "Working", "Requesting", "Thinking", "Working", "Working" };
    for (activities, labels) |activity, expected| {
        subagent.activity = activity;
        try app.subagents.update(subagent);
        _ = try t.settle(ctx, &app);
        const id = ctx.find_tag("subagent_status") orelse return error.MissingRow;
        const slot = ctx.box_of(id) orelse return error.MissingCenter;
        for (ctx.commands.items) |cmd| {
            if (cmd.kind != .text or !slot.contains(cmd.box.center())) continue;
            if (@abs(slot.center().x - cmd.box.center().x) > 1) continue;
            try testing.expectEqualStrings(expected, ctx.event_text(cmd.kind.text.text));
            break;
        } else return error.MissingCenterLabel;
        subagent.running_tool = null;
    }
    const states = [_][]const u8{ "done", "running", "sleeping", "queued" };
    for (states, [_]bool{ false, true, false, false }) |state, paused| {
        subagent.state = state;
        subagent.paused = paused;
        try app.subagents.update(subagent);
        _ = try t.settle(ctx, &app);
        const id = ctx.find_tag("subagent_status") orelse return error.MissingRow;
        const row = ctx.box_of(id) orelse return error.MissingRow;
        for (ctx.commands.items) |cmd| {
            if (cmd.kind != .text or !row.contains(cmd.box.center())) continue;
            try testing.expect(@abs(row.center().x - cmd.box.center().x) > 1);
        }
    }
}

test "subagent tabs: only the root's fresh updates change the roster; subagent input stays local" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    var app: App = .init(testing.allocator);
    defer app.deinit();
    try app.set_current("s_1");
    var event = try std.json.parseFromSliceLeaky(
        ymir_client.wire.Event,
        scratch,
        "{\"session\":\"s_2\",\"seq\":5,\"type\":\"subagent.updated\"," ++
            "\"data\":{\"session\":\"w\",\"state\":\"running\"}}",
        .{},
    );
    try testing.expectEqual(.ignored, try link.apply(&app, scratch, .{ .event = event }));
    try testing.expectEqual(0, app.subagent_count());
    event.session = "s_1";
    try testing.expectEqual(.applied, try link.apply(&app, scratch, .{ .event = event }));
    try testing.expectEqual(.ignored, try link.apply(&app, scratch, .{ .event = event }));
    app.intent = .{ .submit = .queue };
    app.open_subagent(0);
    try testing.expectEqual(.subagent_read, app.take_intent());
    app.intent = .interrupt;
    try testing.expectEqual(.none, app.take_intent());
    event.seq = null;
    event.data = try std.json.parseFromSliceLeaky(ymir_client.wire.Value, scratch,
        \\{"session":"w","state":"done"}
    , .{});
    try testing.expectEqual(.applied, try link.apply(&app, scratch, .{ .event = event }));
    try testing.expectEqual(1, app.subagent_count());
    try testing.expectEqualStrings("Done", app.subagents.status(0));
    // Keyboard, paste and Escape on the read-only subagent must not reach Main's draft.
    const ctx = try Context.create(testing.allocator, .{});
    defer ctx.destroy(testing.allocator);
    var t: Testing = .init(testing.allocator, .cells(100, 16));
    defer t.deinit();
    app.focus = .composer;
    _ = try t.settle(ctx, &app);
    try t.paste("subagent-only");
    try t.press_key(.enter, .{});
    try t.press_key(.escape, .{});
    _ = try t.settle(ctx, &app);
    try testing.expectEqualStrings("", app.composer.text());
    try testing.expectEqual(.none, app.take_intent());
    app.close_subagent_tab(0);
    _ = try link.apply(&app, scratch, .{ .event = event });
    try testing.expectEqual(0, app.subagent_tab_count());
    try testing.expectEqualStrings("s_1", app.current().?);
    app.intent = .{ .submit = .queue };
    try testing.expectEqual(app_file.Intent{ .submit = .queue }, app.take_intent());
}

// reference: src/gui/app_subagents.odin:867 (load_subagent reads the subagent's own transcript into
// its view; subagent_tick reads it again while it runs) and app_subagent_refresh_test.odin:136.
test "subagent timeline: the tab shows its own transcript and its live events" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var host: FakeHost = try .init(testing.io);
    defer host.deinit(testing.io);
    var client: Client = try .init(gpa, testing.io, .{
        .name = "subagent-timeline",
        .timeout_ms = TIMEOUT_MS,
    });
    defer client.deinit();
    try client.connect(host.path());
    const peer = try host.server.accept(testing.io);
    defer peer.close(testing.io);
    var writer = peer.writer(testing.io, &.{});
    try writer.interface.writeAll(
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"last_seq\":1,\"snapshot\":{" ++
            "\"snapshot_seq\":1,\"session\":{\"id\":\"w\",\"title\":\"Run\"," ++
            "\"status\":\"running\",\"last_seq\":1}," ++
            "\"items\":[{\"id\":\"a_1\",\"kind\":\"agent_message\",\"status\":\"completed\"," ++
            "\"data\":{\"text\":\"Subagent transcript\"}}]}}}\n",
    );
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const scratch = arena.allocator();
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_current("root");
    try app.subagents.update(.{ .session = "w", .state = "running" });
    app.open_subagent(0);
    var buffer: [@import("../pages/chat/subagents/subagent_tabs.zig").EMPTY_TEXT_BYTES_MAX]u8 =
        undefined;
    try testing.expectEqualStrings("Loading…", app.subagent_empty_text(&buffer));
    try link.perform(&app, &client, scratch, .{ .id = "project" });
    try settle_async_kind(&app, &client, scratch, .{ .id = "project" }, .session_subscribe);
    try testing.expectEqual(1, app.subagent_timeline.row_count());
    try testing.expectEqual(0, app.timeline.row_count());
    const event = try std.json.parseFromSliceLeaky(ymir_client.wire.Event, scratch,
        \\{"session":"w","seq":2,"type":"item.started","item":"a_2",
        \\"data":{"id":"a_2","kind":"agent_message","status":"completed",
        \\"data":{"text":"Live line"}}}
    , .{});
    try testing.expectEqual(.applied, try link.apply(&app, scratch, .{ .event = event }));
    try testing.expectEqual(.ignored, try link.apply(&app, scratch, .{ .event = event }));
    try testing.expectEqual(2, app.subagent_timeline.row_count());
    try testing.expectEqual(0, app.timeline.row_count());
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .cells(100, 24));
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    try testing.expect(std.mem.find(u8, t.recorded(), "Subagent transcript") != null);
    try testing.expect(std.mem.find(u8, t.recorded(), "Live line") != null);
}

// reference: src/gui/app_subagent_activity_test.odin:196 (the center layout of a running subagent
// whose phase is Tool draws "Working" in its status row) and app_layout.odin:957 (a subagent tab
// draws no working line: its live phase is the status row's).
test "subagent tab: a long bash call shows the running tool and the subagent's live phase" {
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const scratch = arena.allocator();
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_current("root");
    try app.subagents.update(.{
        .session = "w",
        .state = "running",
        .agent = "ymir",
        .activity = "tool",
        .model = "fake/fake-model",
    });
    app.open_subagent(0);
    const own = try std.json.parseFromSliceLeaky(ymir_client.wire.Snapshot, scratch,
        \\{"snapshot_seq":2,"session":{"id":"w","status":"running","last_seq":2},"items":[
        \\{"id":"u","kind":"user_message","status":"completed","data":{"text":"Run the build."}},
        \\{"id":"t","kind":"tool_call","status":"running","at":"2026-12-02T10:00:00.000Z",
        \\"data":{"tool":"bash","args":{"command":"zig build -j2"}}}]}
    , .{ .ignore_unknown_fields = true });
    try app.subagent_timeline.load(scratch, own);
    app.set_subagent_load("w", .ready);
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1280, .height = 800 }, 1));
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    const recorded = t.recorded();
    try testing.expect(std.mem.find(u8, recorded, "Run the build.") != null);
    try testing.expect(std.mem.find(u8, recorded, " · 1 running\"") != null);
    try testing.expect(std.mem.find(u8, recorded, "\"Working\"") != null);
    try testing.expect(std.mem.find(u8, recorded, "Working for") == null);
}

// no reference test: `git grep -n subagent_id a0301b53d -- 'src/gui/*_test.odin'` finds only the
// scroll key (app_diff_refresh_test.odin:10) and the counts (app_subagent_diff_test.odin); the rule
// is src/gui/app_panel.odin:182-217 (a subagent tab lists its own view's recorded changes).
test "subagent diff: a subagent tab lists the subagent's own recorded edits, not the root's" {
    const gpa = testing.allocator;
    var client: Client = try .init(gpa, testing.io, .{ .name = "subagent-diff" });
    defer client.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const scratch = arena.allocator();
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_current("root");
    const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    const root = try std.json.parseFromSliceLeaky(ymir_client.wire.Snapshot, scratch,
        \\{"snapshot_seq":2,"session":{"id":"root","status":"idle","last_seq":2},"items":[
        \\{"id":"u","kind":"user_message","status":"completed","data":{"text":"go"}},
        \\{"id":"f","kind":"file_change","status":"completed","data":{"path":"root.zig",
        \\"kind":"modify","diff":"--- a/root.zig\n+++ b/root.zig\n@@ -1 +1 @@\n-a\n+b"}}]}
    , options);
    try app.timeline.load(scratch, root);
    try app.subagents.update(.{ .session = "w", .state = "running" });
    // The root's own view lists its recorded edits; that choice comes back on Main.
    app.diff.pick = .all;
    app.open_subagent(0);
    const own = try std.json.parseFromSliceLeaky(ymir_client.wire.Snapshot, scratch,
        \\{"snapshot_seq":2,"session":{"id":"w","status":"running","last_seq":2},"items":[
        \\{"id":"u","kind":"user_message","status":"completed","data":{"text":"edit"}},
        \\{"id":"f","kind":"file_change","status":"completed","data":{"path":"own.zig",
        \\"kind":"modify","diff":"--- a/own.zig\n+++ b/own.zig\n@@ -1 +1,2 @@\n-a\n+b\n+c"}}]}
    , options);
    try app.subagent_timeline.load(scratch, own);
    app.set_subagent_load("w", .ready);
    app.intent = .none;
    app.diff.pick = .all;
    app.panel_show();
    try link.perform(&app, &client, scratch, .{ .id = "project" });
    try testing.expectEqual(1, app.diff.count);
    try testing.expectEqualStrings("own.zig", app.diff.path(0));
    try testing.expectEqual(2, app.diff.files[0].add);
    try testing.expectEqual(1, app.diff.files[0].del);
    // A live edit of the subagent loads its diff again.
    try testing.expect(!app.diff_pending);
    for ([_][]const u8{ "item.started", "item.completed" }, 3..) |kind, seq| {
        const text = try std.fmt.allocPrint(scratch,
            \\{{"session":"w","seq":{d},"type":"{s}","item":"g","data":{{"id":"g",
            \\"kind":"file_change","status":"completed","data":{{"path":"two.zig","kind":"modify",
            \\"diff":"--- a/two.zig\n+++ b/two.zig\n@@ -1 +1 @@\n-a\n+b"}}}}}}
        , .{ seq, kind });
        const event = try std.json.parseFromSliceLeaky(ymir_client.wire.Event, scratch, text, .{});
        try testing.expectEqual(.applied, try link.apply(&app, scratch, .{ .event = event }));
    }
    try testing.expect(app.diff_pending);
    try link.perform(&app, &client, scratch, .{ .id = "project" });
    try testing.expectEqual(2, app.diff.count);
    // Back on Main, the root's own edits list again.
    app.activate_subagent_tab(null);
    app.intent = .none;
    app.diff_pending = true;
    try link.perform(&app, &client, scratch, .{ .id = "project" });
    try testing.expectEqual(1, app.diff.count);
    try testing.expectEqualStrings("root.zig", app.diff.path(0));
}

/// A snapshot of session `id` whose one turn edits each of `paths` (one changed line each).
fn edits_snapshot(
    scratch: std.mem.Allocator,
    id: []const u8,
    paths: []const []const u8,
) !ymir_client.wire.Snapshot {
    var out: std.Io.Writer.Allocating = .init(scratch);
    const w = &out.writer;
    try w.print("{{\"snapshot_seq\":2,\"session\":{{\"id\":\"{s}\",\"status\":\"idle\"," ++
        "\"last_seq\":2}},\"items\":[{{\"id\":\"u\",\"turn\":\"t1\",\"kind\":\"user_message\"," ++
        "\"status\":\"completed\",\"data\":{{\"text\":\"go\"}}}}", .{id});
    for (paths, 0..) |path, i| {
        try w.print(",{{\"id\":\"f{d}\",\"turn\":\"t1\",\"kind\":\"file_change\"," ++
            "\"status\":\"completed\"," ++
            "\"data\":{{\"path\":\"{s}\",\"kind\":\"modify\",\"diff\":\"--- a/{s}\\n" ++
            "+++ b/{s}\\n@@ -1 +1 @@\\n-a\\n+b\"}}}}", .{ i, path, path, path });
    }
    try w.writeAll("]}");
    return std.json.parseFromSliceLeaky(ymir_client.wire.Snapshot, scratch, out.written(), .{
        .ignore_unknown_fields = true,
    });
}

const BudgetCase = enum { parts, bytes, spans };

/// A file change of `path` with one changed line.
fn budget_change(w: *std.Io.Writer, index: usize, path: []const u8) !void {
    try w.print(",{{\"id\":\"c{d}\",\"kind\":\"file_change\",\"status\":\"completed\"," ++
        "\"data\":{{\"path\":\"{s}\",\"kind\":\"modify\",\"diff\":\"--- a/{s}\\n" ++
        "+++ b/{s}\\n@@ -1 +1 @@\\n-a\\n+b\"}}}}", .{ index, path, path, path });
}

/// A snapshot of session "root" whose recorded edits pass one budget of the recorded diff:
/// 2048 parts, 256 KiB of patch text (a tool patch keeps at most 64 KiB), or 4096 spans.
fn budget_snapshot(scratch: std.mem.Allocator, case: BudgetCase) !ymir_client.wire.Snapshot {
    var out: std.Io.Writer.Allocating = .init(scratch);
    const w = &out.writer;
    try w.writeAll("{\"snapshot_seq\":2,\"session\":{\"id\":\"root\",\"status\":\"idle\"," ++
        "\"last_seq\":2},\"items\":[{\"id\":\"u\",\"kind\":\"user_message\"," ++
        "\"status\":\"completed\",\"data\":{\"text\":\"go\"}}");
    switch (case) {
        .parts => for (0..2100) |index| try budget_change(w, index, "a.zig"),
        .bytes => {
            for (0..5) |index| {
                try w.print(",{{\"id\":\"big{d}\",\"kind\":\"tool_call\"," ++
                    "\"status\":\"completed\",\"data\":{{\"tool\":\"write\"," ++
                    "\"args\":{{\"path\":\"big.txt\"}},\"result\":{{\"patch\":\"", .{index});
                for (0..(60 << 10) / 8) |_| try w.writeAll("+xxxxxx\\n");
                try w.writeAll("\"}}}");
            }
            try budget_change(w, 0, "a.zig");
        },
        .spans => for (0..2) |index| {
            try w.print(",{{\"id\":\"s{d}\",\"kind\":\"tool_call\",\"status\":\"completed\"," ++
                "\"data\":{{\"tool\":\"write\",\"args\":{{\"path\":\"s.zig\"}}," ++
                "\"result\":{{\"patch\":\"", .{index});
            for (0..10_000) |_| try w.writeAll("+a\\n");
            try w.writeAll("\"},\"x-ymir/highlight\":[{\"field\":\"result.patch\",\"spans\":[");
            for (0..10_000) |line| {
                if (line > 0) try w.writeByte(',');
                try w.print("[{d},1,1]", .{line * 3 + 1});
            }
            try w.writeAll("]}]}}");
        },
    }
    try w.writeAll("]}");
    return std.json.parseFromSliceLeaky(ymir_client.wire.Snapshot, scratch, out.written(), .{
        .ignore_unknown_fields = true,
    });
}

// no reference test: the Odin app groups recorded changes with no budget
// (src/gui/app_subagent_diff.odin:61, diff.group); a limit here cuts and says so.
test "recorded diff: a session past a patch budget lists what fits and shows the note" {
    const gpa = testing.allocator;
    for (std.enums.values(BudgetCase)) |case| {
        var client: Client = try .init(gpa, testing.io, .{ .name = "recorded-budget" });
        defer client.deinit();
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const scratch = arena.allocator();
        var app: App = .init(gpa);
        defer app.deinit();
        try app.set_current("root");
        try app.timeline.load(scratch, try budget_snapshot(scratch, case));
        app.diff.pick = .all;
        app.panel_show();
        app.intent = .none;
        try link.perform(&app, &client, scratch, .{ .id = "project" });
        try testing.expectEqualStrings("", app.composer.notice());
        try testing.expect(app.diff.truncated);
        switch (case) {
            .parts => {
                try testing.expectEqual(1, app.diff.count);
                try testing.expectEqualStrings("a.zig", app.diff.path(0));
                try testing.expectEqual(2048, app.diff.files[0].add);
            },
            .bytes => {
                // Four writes fit the 256 KiB, the fifth is left out; the small edit fits.
                try testing.expectEqual(2, app.diff.count);
                try testing.expectEqualStrings("big.txt", app.diff.path(0));
                try testing.expectEqual(4 * 7680, app.diff.files[0].add);
                try testing.expectEqualStrings("a.zig", app.diff.path(1));
            },
            .spans => {
                // Past the file's span budget, the second write keeps its text.
                try testing.expectEqual(1, app.diff.count);
                try testing.expectEqualStrings("s.zig", app.diff.path(0));
                try testing.expectEqual(20_000, app.diff.files[0].add);
            },
        }
        const ctx = try Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var t: Testing = .init(gpa, .pixels(.{ .width = 1480, .height = 800 }, 1));
        defer t.deinit();
        _ = try t.settle(ctx, &app);
        try testing.expect(ctx.find_tag("diff_truncated") != null);
    }
}

// reference: src/gui/app_diff.odin:180-189 (diff_view_switch: the Session source is the view's
// own changes) and src/gui/app_panel_keep.odin:123-160 (panel_keep_save and panel_keep_load,
// per subagent id): session -> A -> B -> A -> session -> B.
test "subagent diff: each view lists its own changes and gets back its own panel choices" {
    const gpa = testing.allocator;
    var client: Client = try .init(gpa, testing.io, .{ .name = "subagent-diff-keep" });
    defer client.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const scratch = arena.allocator();
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_current("root");
    try app.timeline.load(scratch, try edits_snapshot(scratch, "root", &.{ "r1.zig", "r2.zig" }));
    try app.subagents.update(.{ .session = "wa", .state = "running" });
    try app.subagents.update(.{ .session = "wb", .state = "running" });
    app.diff.pick = .all;
    app.panel_show();
    app.intent = .none;
    try link.perform(&app, &client, scratch, .{ .id = "project" });
    try testing.expectEqual(2, app.diff.count);
    try testing.expectEqualStrings("r1.zig", app.diff.path(0));
    // The session's own choices: a closed section, a picked file, a scroll and a selection.
    const selection: @FieldType(@TypeOf(app.diff.body), "selection") = .{
        .file = 1,
        .anchor = .{ .row = 2, .byte = 0 },
        .end = .{ .row = 3, .byte = 1 },
        .lines = true,
        .dragging = false,
    };
    app.diff.files[0].open = false;
    app.diff.picked_file = 1;
    app.diff.body.first = 3;
    app.diff.body.selection = selection;
    // Session -> A: the subagent's own changes, with none of the session's choices.
    app.open_subagent(0);
    app.toggle_subagent_tab_pin(0);
    try app.subagent_timeline.load(scratch, try edits_snapshot(scratch, "wa", &.{
        "a1.zig", "a2.zig", "a3.zig",
    }));
    app.set_subagent_load("wa", .ready);
    app.intent = .none;
    try link.perform(&app, &client, scratch, .{ .id = "project" });
    try testing.expectEqual(3, app.diff.count);
    try testing.expectEqualStrings("a1.zig", app.diff.path(0));
    try testing.expect(app.diff.files[0].open);
    try testing.expectEqual(null, app.diff.picked_file);
    try testing.expectEqual(0, app.diff.body.first);
    try testing.expectEqual(null, app.diff.body.selection);
    app.diff.files[2].open = false;
    app.diff.body.first = 2;
    // A -> B: B's own changes; B picks its turn 1.
    app.open_subagent(1);
    app.toggle_subagent_tab_pin(1);
    try app.subagent_timeline.load(scratch, try edits_snapshot(scratch, "wb", &.{"b1.zig"}));
    app.set_subagent_load("wb", .ready);
    app.intent = .none;
    try link.perform(&app, &client, scratch, .{ .id = "project" });
    try testing.expectEqual(1, app.diff.count);
    try testing.expectEqualStrings("b1.zig", app.diff.path(0));
    try testing.expect(app.diff.files[0].open);
    app.diff.pick = .turn;
    app.diff.turn = 1;
    app.diff_pending = true;
    try link.perform(&app, &client, scratch, .{ .id = "project" });
    try testing.expectEqual(1, app.diff.count);
    app.diff.files[0].open = false;
    // B -> A: A's changes, its closed section and its scroll come back.
    app.activate_subagent_tab(0);
    app.intent = .none;
    try link.perform(&app, &client, scratch, .{ .id = "project" });
    try testing.expectEqual(3, app.diff.count);
    try testing.expectEqualStrings("a1.zig", app.diff.path(0));
    try testing.expectEqual(.all, app.diff.pick);
    try testing.expect(app.diff.files[0].open);
    try testing.expect(!app.diff.files[2].open);
    try testing.expectEqual(2, app.diff.body.first);
    // A -> session: the session's changes and all its choices come back.
    app.activate_subagent_tab(null);
    app.intent = .none;
    try link.perform(&app, &client, scratch, .{ .id = "project" });
    try testing.expectEqual(2, app.diff.count);
    try testing.expectEqualStrings("r1.zig", app.diff.path(0));
    try testing.expectEqual(.all, app.diff.pick);
    try testing.expect(!app.diff.files[0].open);
    try testing.expect(app.diff.files[1].open);
    try testing.expectEqual(1, app.diff.picked_file);
    try testing.expectEqual(3, app.diff.body.first);
    try testing.expectEqual(selection, app.diff.body.selection);
    // Session -> B: B's turn and its closed section come back.
    app.activate_subagent_tab(1);
    app.intent = .none;
    try link.perform(&app, &client, scratch, .{ .id = "project" });
    try testing.expectEqual(1, app.diff.count);
    try testing.expectEqualStrings("b1.zig", app.diff.path(0));
    try testing.expectEqual(.turn, app.diff.pick);
    try testing.expectEqual(1, app.diff.turn);
    try testing.expect(!app.diff.files[0].open);
}

// reference: src/gui/app_surfaces.odin:13 (each open session has its own surface tabs); the user
// asked the same per subagent view (lane FT, 2026-12-03), saved in the view's panel keep.
test "subagent diff: each view keeps its own file tab and Diff state over switches" {
    const gpa = testing.allocator;
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_current("root");
    try app.subagents.update(.{ .session = "wx", .state = "running" });
    // The session opens file A and shows it.
    try testing.expect(app.files.open(.{ .path = "src/a.zig" }));
    app.diff.file_shown = true;
    // Session -> X: X has no file tab yet.
    app.open_subagent(0);
    app.toggle_subagent_tab_pin(0);
    try testing.expectEqual(null, app.files.open_path());
    try testing.expect(!app.diff.file_shown);
    // X opens file B and goes back to its Diff.
    try testing.expect(app.files.open(.{ .path = "src/b.zig" }));
    app.diff.file_shown = false;
    // X -> session: file A, shown.
    app.activate_subagent_tab(null);
    try testing.expectEqualStrings("src/a.zig", app.files.open_path().?);
    try testing.expect(app.diff.file_shown);
    try testing.expect(app.files.wanted_path() != null);
    // Session -> X: file B, with X's Diff on screen.
    app.activate_subagent_tab(0);
    try testing.expectEqualStrings("src/b.zig", app.files.open_path().?);
    try testing.expect(!app.diff.file_shown);
    // X closes its file; the session keeps file A.
    app.files.open_len = 0;
    app.activate_subagent_tab(null);
    try testing.expectEqualStrings("src/a.zig", app.files.open_path().?);
    app.activate_subagent_tab(0);
    try testing.expectEqual(null, app.files.open_path());
    // A switch to another session and back keeps the session's file tab.
    app.activate_subagent_tab(null);
    try app.set_current("other");
    try testing.expectEqual(null, app.files.open_path());
    try app.set_current("root");
    try testing.expectEqualStrings("src/a.zig", app.files.open_path().?);
    try testing.expect(app.diff.file_shown);
}

test "link: fs/read subagent sends the parent and subagent for a preview and an ask excerpt" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var host: FakeHost = try .init(testing.io);
    defer host.deinit(testing.io);
    var client: Client = try .init(gpa, testing.io, .{
        .name = "subagent-files",
        .timeout_ms = TIMEOUT_MS,
    });
    defer client.deinit();
    try client.connect(host.path());
    const peer = try host.server.accept(testing.io);
    defer peer.close(testing.io);
    client.served = .initOne(.@"fs/read");
    var writer = peer.writer(testing.io, &.{});
    try writer.interface.writeAll(
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"text\":\"hi\",\"size\":2}}\n" ++
            "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"text\":\"hi\",\"size\":2}}\n",
    );
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_current("root");
    try app.subagents.update(.{ .session = "wa", .state = "done" });
    app.open_subagent(0);
    try testing.expect(app.files.open(.{ .path = "notes" }));
    _ = try app.card.ask.ref_text(gpa, "notes:1", "notes", 1);
    app.intent = .read_path;
    try link.perform(&app, &client, arena.allocator(), .{ .id = "project" });
    var buffer: [4096]u8 = undefined;
    var reader = peer.reader(testing.io, &buffer);
    for ([_][]const u8{ "\"range\"", "\"line_range\"" }) |window| {
        const req = try reader.interface.takeDelimiter('\n') orelse return error.NoRequest;
        try testing.expect(std.mem.find(u8, req, "\"method\":\"fs/read\"") != null);
        try testing.expect(std.mem.find(u8, req, window) != null);
        try testing.expect(std.mem.find(u8, req, "\"session\":\"root\"") != null);
        try testing.expect(std.mem.find(u8, req, "\"subagent\":\"wa\"") != null);
    }
}

/// A `vcs/diff` reply of id `id` that lists `paths` (one added line each).
fn git_reply(comptime id: u32, comptime paths: []const []const u8) []const u8 {
    comptime var files: []const u8 = "";
    inline for (paths, 0..) |path, i| {
        files = files ++ (if (i == 0) "" else ",") ++
            "{\"path\":\"" ++ path ++ "\",\"status\":\"modified\",\"added\":1}";
    }
    return std.fmt.comptimePrint(
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"diff\":\"\",\"files\":[{s}]}}}}\n",
        .{ id, files },
    );
}

// reference: src/gui/app_panel_keep.odin:123-160 (panel_keep_save and panel_keep_load run for
// every tab, Git ones too) and app_subagent_git.odin:75-96 (a view change asks the subagent's
// own Git source again): session -> A -> session -> A on the Changes source.
test "subagent diff: a Git source loads each view's own changes and gets back its panel choices" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var host: FakeHost = try .init(testing.io);
    defer host.deinit(testing.io);
    var client: Client = try .init(gpa, testing.io, .{
        .name = "subagent-git-keep",
        .timeout_ms = TIMEOUT_MS,
    });
    defer client.deinit();
    try client.connect(host.path());
    const peer = try host.server.accept(testing.io);
    defer peer.close(testing.io);
    var writer = peer.writer(testing.io, &.{});
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const scratch = arena.allocator();
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_current("root");
    try app.subagents.update(.{ .session = "wa", .state = "running" });
    app.diff.pick = .changes;
    app.panel_show();
    app.intent = .none;
    app.diff_pending = true;
    try link.perform(&app, &client, scratch, .{ .id = "project" });
    try writer.interface.writeAll(comptime git_reply(1, &.{ "root.txt", "b.txt" }));
    try testing.expect(try read_ready(&app, &client, scratch, .{ .id = "project" }));
    try testing.expectEqual(2, app.diff.count);
    try testing.expectEqualStrings("root.txt", app.diff.path(0));
    app.diff.files[1].open = false;
    app.diff.body.first = 1;
    // Session -> A: A's own worktree changes, with none of the session's choices.
    app.open_subagent(0);
    app.toggle_subagent_tab_pin(0);
    app.intent = .none;
    try testing.expect(app.diff_pending);
    try link.perform(&app, &client, scratch, .{ .id = "project" });
    try writer.interface.writeAll(comptime git_reply(2, &.{ "a.txt", "w_a.txt" }));
    try testing.expect(try read_ready(&app, &client, scratch, .{ .id = "project" }));
    try testing.expectEqual(.changes, app.diff.pick);
    try testing.expectEqual(2, app.diff.count);
    try testing.expectEqualStrings("a.txt", app.diff.path(0));
    try testing.expect(app.diff.files[1].open);
    try testing.expectEqual(0, app.diff.body.first);
    app.diff.files[0].open = false;
    // A -> session: the session's changes, its closed section and its scroll come back.
    app.activate_subagent_tab(null);
    app.intent = .none;
    try testing.expect(app.diff_pending);
    try link.perform(&app, &client, scratch, .{ .id = "project" });
    try writer.interface.writeAll(comptime git_reply(3, &.{ "root.txt", "b.txt" }));
    try testing.expect(try read_ready(&app, &client, scratch, .{ .id = "project" }));
    try testing.expectEqualStrings("root.txt", app.diff.path(0));
    try testing.expect(app.diff.files[0].open);
    try testing.expect(!app.diff.files[1].open);
    try testing.expectEqual(1, app.diff.body.first);
    // Session -> A: A's changes and its closed section come back.
    app.activate_subagent_tab(0);
    app.intent = .none;
    try link.perform(&app, &client, scratch, .{ .id = "project" });
    try writer.interface.writeAll(comptime git_reply(4, &.{ "a.txt", "w_a.txt" }));
    try testing.expect(try read_ready(&app, &client, scratch, .{ .id = "project" }));
    try testing.expectEqualStrings("a.txt", app.diff.path(0));
    try testing.expect(!app.diff.files[0].open);
    try testing.expect(app.diff.files[1].open);
    try app.subagents.update(.{ .session = "wb", .state = "running" });
    app.open_subagent(1);
    app.intent = .none;
    try testing.expect(!app.diff.subagent.active);
    try testing.expectEqual(0, app.diff.count);
    try link.perform(&app, &client, scratch, .{ .id = "project" });
    try writer.interface.writeAll(comptime git_reply(5, &.{"subagent-b.txt"}));
    try testing.expect(try read_ready(&app, &client, scratch, .{ .id = "project" }));
    try testing.expectEqualStrings("subagent-b.txt", app.diff.path(0));
    // Each load asked for its own view: the subagent's carries its id.
    var buffer: [8192]u8 = undefined;
    var reader = peer.reader(testing.io, &buffer);
    for ([_]bool{ false, true, false, true }) |subagent| {
        const request = try reader.interface.takeDelimiter('\n') orelse return error.NoRequest;
        try testing.expect(std.mem.find(u8, request, "\"method\":\"vcs/diff\"") != null);
        try testing.expectEqual(subagent, std.mem.find(u8, request, "\"subagent\":\"wa\"") != null);
    }
    const request = try reader.interface.takeDelimiter('\n') orelse return error.NoRequest;
    try testing.expect(std.mem.find(u8, request, "\"subagent\":\"wb\"") != null);
}

// no reference test: git grep -n 'runs' a0301b53d -- src/gui/app_subagents.odin (the reference
//   reads the run folder itself; audit 1202 B4 showed "Transcript file not found")
test "subagent timeline: a finished subagent with no session reads its transcript by subscribe" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var host: FakeHost = try .init(testing.io);
    defer host.deinit(testing.io);
    var client: Client = try .init(gpa, testing.io, .{
        .name = "subagent-run-folder",
        .timeout_ms = TIMEOUT_MS,
    });
    defer client.deinit();
    try client.connect(host.path());
    const peer = try host.server.accept(testing.io);
    defer peer.close(testing.io);
    var writer = peer.writer(testing.io, &.{});
    // Subscribe reads the run folder directly (work.zig `subscribe`) with no session/read.
    try writer.interface.writeAll(
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"last_seq\":1,\"snapshot\":{" ++
            "\"snapshot_seq\":1,\"session\":{\"id\":\"yw_d\",\"title\":\"audit subagent\"," ++
            "\"status\":\"idle\",\"last_seq\":1}," ++
            "\"items\":[{\"id\":\"a_1\",\"kind\":\"agent_message\",\"status\":\"completed\"," ++
            "\"data\":{\"text\":\"Subagent transcript\"}}]}}}\n",
    );
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_current("root");
    try app.subagents.update(.{ .session = "yw_d", .state = "done" });
    app.open_subagent(0);
    try link.perform(&app, &client, arena.allocator(), .{ .id = "project" });
    try settle_async_kind(&app, &client, arena.allocator(), .{ .id = "project" }, .session_subscribe);
    try testing.expectEqual(1, app.subagent_timeline.row_count());
    var buffer: [@import("../pages/chat/subagents/subagent_tabs.zig").EMPTY_TEXT_BYTES_MAX]u8 =
        undefined;
    try testing.expectEqualStrings("(empty)", app.subagent_empty_text(&buffer));
    // The run's own title names it, also after a restart (audit 1202 M9: "Unnamed subagent").
    try testing.expectEqualStrings("audit subagent", app.subagent_label(0));
}

/// Applies the events that came, up to a limit.
fn drain_events(app: *App, client: *Client, scratch: std.mem.Allocator) !u32 {
    var applied: u32 = 0;
    for (0..16) |_| {
        const message = try client.poll_message(scratch) orelse return applied;
        if (try link.apply(app, scratch, message) == .applied) applied += 1;
    }
    return error.TooManyMessages;
}

/// Lets the next ask for a run's events come due, then performs it.
fn poll_subagent(
    t: *Testing,
    ctx: *Context,
    app: *App,
    client: *Client,
    scratch: std.mem.Allocator,
) !void {
    _ = try t.settle(ctx, app);
    t.clock_ms += app_file.SUBAGENT_POLL_MS;
    _ = try t.settle(ctx, app);
    try testing.expectEqual(app_file.Intent.subagent_poll, app.intent);
    try link.perform(app, client, scratch, .{ .id = "project" });
}

// reference: app_subagents.odin:902 (subagent_tick reads the subagent's transcript again while
// it runs). The user's capture of 2026-12-04: "Thinking for 27m 11s" stayed the last row while
// the subagent ran dozens of tools; the host sends no event of a run read from its run folder.
test "subagent run: a run read from its run folder shows each new thought, tool row and result" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var host: FakeHost = try .init(testing.io);
    defer host.deinit(testing.io);
    var client: Client = try .init(gpa, testing.io, .{
        .name = "subagent-run-poll",
        .timeout_ms = TIMEOUT_MS,
    });
    defer client.deinit();
    try client.connect(host.path());
    const peer = try host.server.accept(testing.io);
    defer peer.close(testing.io);
    var writer = peer.writer(testing.io, &.{});
    try writer.interface.writeAll(
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"last_seq\":1,\"snapshot\":{" ++
            "\"snapshot_seq\":1,\"session\":{\"id\":\"yw_r\",\"status\":\"idle\",\"last_seq\":1}," ++
            "\"items\":[{\"id\":\"u_1\",\"kind\":\"user_message\",\"status\":\"completed\"," ++
            "\"turn\":\"t1\",\"data\":{\"text\":\"Scan the tree.\"}}," ++
            "{\"id\":\"r_1\",\"kind\":\"reasoning\",\"status\":\"running\",\"turn\":\"t1\"," ++
            "\"data\":{\"text\":\"Plan the scan.\"}}]}}}\n",
    );
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const scratch = arena.allocator();
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_current("root");
    try app.subagents.update(.{ .session = "yw_r", .state = "running" });
    app.open_subagent(0);
    try link.perform(&app, &client, scratch, .{ .id = "project" });
    try settle_async_kind(&app, &client, scratch, .{ .id = "project" }, .session_subscribe);
    try testing.expectEqual(2, app.subagent_timeline.row_count());
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .cells(100, 30));
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    try testing.expect(std.mem.find(u8, t.recorded(), "Thinking") != null);

    // The thought ends and a tool starts.
    try writer.interface.writeAll("{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"last_seq\":1}}\n" ++
        "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"session\":\"yw_r\",\"seq\":2," ++
        "\"type\":\"item.completed\",\"item\":\"r_1\",\"data\":{\"id\":\"r_1\"," ++
        "\"kind\":\"reasoning\",\"status\":\"completed\",\"turn\":\"t1\"," ++
        "\"data\":{\"text\":\"Plan the scan.\"}}}}\n" ++
        "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"session\":\"yw_r\",\"seq\":3," ++
        "\"type\":\"item.started\",\"item\":\"c_1\",\"data\":{\"id\":\"c_1\"," ++
        "\"kind\":\"tool_call\",\"status\":\"running\",\"turn\":\"t1\"," ++
        "\"data\":{\"tool\":\"bash\",\"args\":{\"command\":\"ls -la src\"}}}}}\n");
    try poll_subagent(&t, ctx, &app, &client, scratch);
    try testing.expectEqual(2, try drain_events(&app, &client, scratch));
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(3, app.subagent_timeline.row_count());
    try testing.expect(std.mem.find(u8, t.recorded(), "\"Thought\"") != null);
    try testing.expect(std.mem.find(u8, t.recorded(), "Thinking") == null);
    try testing.expect(
        std.mem.find(u8, t.recorded(), "1 tool · ran 1 command · 1 running\"") != null,
    );

    // The tool's result, then the next tool.
    try writer.interface.writeAll("{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"last_seq\":3}}\n" ++
        "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"session\":\"yw_r\",\"seq\":4," ++
        "\"type\":\"item.completed\",\"item\":\"c_1\",\"data\":{\"id\":\"c_1\"," ++
        "\"kind\":\"tool_call\",\"status\":\"completed\",\"turn\":\"t1\"," ++
        "\"data\":{\"tool\":\"bash\",\"args\":{\"command\":\"ls -la src\"}," ++
        "\"output\":\"main.zig\\n\"}}}}\n" ++
        "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"session\":\"yw_r\",\"seq\":5," ++
        "\"type\":\"item.started\",\"item\":\"c_2\",\"data\":{\"id\":\"c_2\"," ++
        "\"kind\":\"tool_call\",\"status\":\"running\",\"turn\":\"t1\"," ++
        "\"data\":{\"tool\":\"bash\",\"args\":{\"command\":\"wc -l src/main.zig\"}}}}}\n");
    try poll_subagent(&t, ctx, &app, &client, scratch);
    try testing.expectEqual(2, try drain_events(&app, &client, scratch));
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(4, app.subagent_timeline.row_count());
    try testing.expect(
        std.mem.find(u8, t.recorded(), "2 tools · ran 2 commands · 1 running\"") != null,
    );

    // The subagent ends: one more ask brings its last events, then the asks stop.
    try app.subagents.update(.{ .session = "yw_r", .state = "done" });
    try writer.interface.writeAll("{\"jsonrpc\":\"2.0\",\"id\":4,\"result\":{\"last_seq\":5}}\n" ++
        "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"session\":\"yw_r\",\"seq\":6," ++
        "\"type\":\"item.started\",\"item\":\"a_1\",\"data\":{\"id\":\"a_1\"," ++
        "\"kind\":\"agent_message\",\"status\":\"completed\",\"turn\":\"t1\"," ++
        "\"data\":{\"text\":\"Scan done.\"}}}}\n");
    try poll_subagent(&t, ctx, &app, &client, scratch);
    try testing.expectEqual(1, try drain_events(&app, &client, scratch));
    _ = try t.settle(ctx, &app);
    try testing.expect(std.mem.find(u8, t.recorded(), "Scan done.") != null);
    t.clock_ms += 10 * app_file.SUBAGENT_POLL_MS;
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(app_file.Intent.none, app.intent);
}

// reference: app_subagent_refresh_test.odin:485 (subagent_tab_label uses name at once)
test "subagent objective: subagents/list name shows on tab and survives empty session/read" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var host: FakeHost = try .init(testing.io);
    defer host.deinit(testing.io);
    var client: Client = try .init(gpa, testing.io, .{
        .name = "subagent-name",
        .timeout_ms = TIMEOUT_MS,
    });
    defer client.deinit();
    try client.connect(host.path());
    const peer = try host.server.accept(testing.io);
    defer peer.close(testing.io);
    var writer = peer.writer(testing.io, &.{});
    try writer.interface.writeAll(
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"last_seq\":1,\"snapshot\":{" ++
            "\"snapshot_seq\":1,\"session\":{\"id\":\"yw_n\",\"title\":\"\"," ++
            "\"status\":\"running\",\"last_seq\":1},\"items\":[]}}}\n",
    );
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_current("root");
    try app.subagents.update(.{ .session = "yw_n", .state = "running", .name = "Refactor parser" });
    app.open_subagent(0);
    // Before subagent_read completes, the tab already shows the subagents/list run name.
    try testing.expectEqualStrings("Refactor parser", app.subagent_tab_label(0));
    // An empty session/read title must not wipe the run name back to "Unnamed subagent".
    try link.perform(&app, &client, arena.allocator(), .{ .id = "project" });
    try settle_async_kind(&app, &client, arena.allocator(), .{ .id = "project" }, .session_subscribe);
    try testing.expectEqualStrings("", app.composer.notice());
    try testing.expectEqualStrings("Refactor parser", app.subagent_tab_label(0));
    // A subagent that first saw an empty name adopts the run name once subagent.updated brings it.
    try app.subagents.update(.{ .session = "yw_late", .state = "running" });
    app.subagents.set_name(app.subagents.find("yw_late").?, "");
    try testing.expectEqualStrings("Unnamed subagent", app.subagent_label(1));
    try app.subagents.update(.{ .session = "yw_late", .state = "running", .name = "Late title" });
    try testing.expectEqualStrings("Late title", app.subagent_label(1));
}

// reference: src/gui/app_subagents.odin:339 (subagent_empty_text); the texts are
// src/i18n/i18n.odin:800-802, 905 and 909 (EN).
test "subagent timeline: an empty view names why it has no rows" {
    var app: App = .init(testing.allocator);
    defer app.deinit();
    try app.set_current("root");
    var buffer: [@import("../pages/chat/subagents/subagent_tabs.zig").EMPTY_TEXT_BYTES_MAX]u8 =
        undefined;
    try testing.expectEqualStrings("Transcript unavailable", app.subagent_empty_text(&buffer));
    try app.subagents.update(.{ .session = "q", .state = "queued" });
    try app.subagents.update(.{ .session = "r", .state = "running" });
    try app.subagents.update(.{ .session = "d", .state = "done" });
    app.open_subagent(0);
    try testing.expectEqualStrings("Queued: at most 4 subagents run at once; " ++
        "it starts when one of them ends", app.subagent_empty_text(&buffer));
    app.open_subagent(1);
    try testing.expectEqualStrings("Loading…", app.subagent_empty_text(&buffer));
    app.set_subagent_load("r", .missing);
    try testing.expectEqualStrings(
        "Starting… its transcript shows once it writes",
        app.subagent_empty_text(&buffer),
    );
    app.set_subagent_load("r", .failed);
    try testing.expectEqualStrings(
        "Transcript could not be read",
        app.subagent_empty_text(&buffer),
    );
    app.set_subagent_load("r", .ready);
    try testing.expectEqualStrings("(empty)", app.subagent_empty_text(&buffer));
    app.open_subagent(2);
    try testing.expectEqualStrings("Loading…", app.subagent_empty_text(&buffer));
    app.set_subagent_load("d", .missing);
    try testing.expectEqualStrings("Transcript file not found", app.subagent_empty_text(&buffer));
}

// no reference test: Zig GUI link S8 stubs replaced (subagents/pause, cleanup, trash, backend)
test "link: quit_pause_subagents calls subagents/pause for running subagents and settles quit" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var host: FakeHost = try .init(testing.io);
    defer host.deinit(testing.io);
    var client: Client = try .init(gpa, testing.io, .{
        .name = "quit-pause-test",
        .timeout_ms = TIMEOUT_MS,
    });
    defer client.deinit();
    try client.connect(host.path());
    var peer = try host.server.accept(testing.io);
    defer peer.close(testing.io);
    client.served.insert(.@"subagents/pause");

    var writer = peer.writer(testing.io, &.{});
    try writer.interface.writeAll("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}\n");

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var app: App = .init(gpa);
    defer app.deinit();
    try app.subagents.update(.{ .session = "yw_run", .state = "running" });
    try app.subagents.update(.{ .session = "yw_done", .state = "done" });
    app.quit_dialog.begin_stop(1, 100);
    app.intent = .quit_pause_subagents;

    try link.perform(&app, &client, arena.allocator(), .{ .id = "p1" });
    try testing.expect(app.quit_dialog.stop_settled(100, 10_000));

    var rbuf: [4096]u8 = undefined;
    var reader = peer.reader(testing.io, &rbuf);
    const req = try reader.interface.takeDelimiterExclusive('\n');
    try testing.expect(std.mem.find(u8, req, "\"method\":\"subagents/pause\"") != null);
    try testing.expect(std.mem.find(u8, req, "\"session\":\"yw_run\"") != null);
}

// reference: src/gui/app_subagent_model.odin:177 (subagent_resume), :218 (toast "%s: %s").
// no reference test: git grep -n -E 'target_resume|subagent_resume\(' a0301b53d
//   -- 'src/gui/*_test.odin'
// reference: src/agent/subagents_test.odin:489 (test_limits_sync_two_windows): the first send
// writes only where no limits are yet, a scan without a change sends nothing, a change sends.
test "link: Settings > Subagents limits go to the host at the start and at each change" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var host: FakeHost = try .init(testing.io);
    defer host.deinit(testing.io);
    var client: Client = try .init(gpa, testing.io, .{
        .name = "subagent-limits-test",
        .timeout_ms = TIMEOUT_MS,
    });
    defer client.deinit();
    try client.connect(host.path());
    var peer = try host.server.accept(testing.io);
    defer peer.close(testing.io);
    client.served.insert(.@"x-ymir/subagents/limits");

    var writer = peer.writer(testing.io, &.{});
    // Two replies only: a request at a scan without a change takes the second one, and the
    // change then waits for a reply that does not come.
    try writer.interface.writeAll("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}\n" ++
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{}}\n");

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var app: App = .init(gpa);
    defer app.deinit();
    app.subagents_max = 4;
    app.subagents_max_session = 4;

    var rbuf: [4096]u8 = undefined;
    var reader = peer.reader(testing.io, &rbuf);
    try link.sync_limits(&app, &client, arena.allocator());
    const first = try reader.interface.takeDelimiter('\n') orelse return error.NoRequest;
    try testing.expect(std.mem.find(u8, first, "\"method\":\"x-ymir/subagents/limits\"") != null);
    try testing.expect(std.mem.find(u8, first, "\"global\":4,\"session\":4") != null);
    try testing.expect(std.mem.find(u8, first, "\"missing\":true") != null);

    for (0..3) |_| try link.sync_limits(&app, &client, arena.allocator());
    app.subagents_max = 12;
    try link.sync_limits(&app, &client, arena.allocator());
    const second = try reader.interface.takeDelimiter('\n') orelse return error.NoRequest;
    try testing.expect(std.mem.find(u8, second, "\"global\":12,\"session\":4") != null);
    try testing.expect(std.mem.find(u8, second, "\"missing\":false") != null);
    try testing.expectEqual(@as(u32, 0), app.toasts.count);
}

test "link: subagent_resume calls subagents/resume and toasts Resume with the run" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var host: FakeHost = try .init(testing.io);
    defer host.deinit(testing.io);
    var client: Client = try .init(gpa, testing.io, .{
        .name = "subagent-resume-test",
        .timeout_ms = TIMEOUT_MS,
    });
    defer client.deinit();
    try client.connect(host.path());
    var peer = try host.server.accept(testing.io);
    defer peer.close(testing.io);
    client.served.insert(.@"subagents/resume");

    var writer = peer.writer(testing.io, &.{});
    try writer.interface.writeAll("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}\n");

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var app: App = .init(gpa);
    defer app.deinit();
    app.pending_resume = try .from("yw_p");
    app.intent = .subagent_resume;

    try link.perform(&app, &client, arena.allocator(), .{ .id = "p1" });
    try testing.expectEqual(null, app.pending_resume);

    var rbuf: [4096]u8 = undefined;
    var reader = peer.reader(testing.io, &rbuf);
    const req = try reader.interface.takeDelimiterExclusive('\n');
    try testing.expect(std.mem.find(u8, req, "\"method\":\"subagents/resume\"") != null);
    try testing.expect(std.mem.find(u8, req, "\"session\":\"yw_p\"") != null);
    try testing.expectEqual(@as(u32, 1), app.toasts.count);
    try testing.expectEqualStrings("Resume: yw_p", app.toasts.items()[0].text());
}

// no reference test: git grep -n -e subagent_model_apply -e wm_tick a0301b53d --
// 'src/gui/*_test.odin' (none). The toast texts come from src/gui/app_subagent_model.odin:222-224
// (wm_tick) and src/i18n/i18n.odin:2112 (target_model).
test "link: a subagent's model pick calls subagents/set_model and toasts the change" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var host: FakeHost = try .init(testing.io);
    defer host.deinit(testing.io);
    var client: Client = try .init(gpa, testing.io, .{
        .name = "subagent-model-test",
        .timeout_ms = TIMEOUT_MS,
    });
    defer client.deinit();
    try client.connect(host.path());
    var peer = try host.server.accept(testing.io);
    defer peer.close(testing.io);
    client.served.insert(.@"subagents/set_model");

    var writer = peer.writer(testing.io, &.{});
    try writer.interface.writeAll("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}\n" ++
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"error\":{\"code\":-32008," ++
        "\"message\":\"no subagent \\\"yw_run\\\"\",\"data\":{\"kind\":\"not_found\"}}}\n");

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var app: App = .init(gpa);
    defer app.deinit();
    const subagent = try @import("../pages/chat/subagents/subagent_tabs.zig").RunId.from("yw_run");
    const typed = "fake/picked";
    @memcpy(app.palette.typed_bytes[0..typed.len], typed);
    app.palette.typed_len = typed.len;
    app.intent = .{ .set_subagent_model = .{ .subagent = subagent, .chosen = .typed } };
    try link.perform(&app, &client, arena.allocator(), .{ .id = "p1" });

    var rbuf: [4096]u8 = undefined;
    var reader = peer.reader(testing.io, &rbuf);
    const req = (try reader.interface.takeDelimiter('\n')) orelse return error.NoRequest;
    try testing.expect(std.mem.find(u8, req, "\"method\":\"subagents/set_model\"") != null);
    try testing.expect(std.mem.find(u8, req, "\"session\":\"yw_run\"") != null);
    try testing.expect(std.mem.find(u8, req, "\"model\":\"fake/picked\"") != null);
    try testing.expectEqual(1, app.toasts.count);
    try testing.expectEqualStrings("yw_run → fake/picked", app.toasts.list[0].text());

    app.intent = .{
        .set_subagent_model = .{ .subagent = subagent, .chosen = .{ .thinking = .high } },
    };
    try link.perform(&app, &client, arena.allocator(), .{ .id = "p1" });
    const second = (try reader.interface.takeDelimiter('\n')) orelse return error.NoRequest;
    try testing.expect(std.mem.find(u8, second, "\"thinking\":\"high\"") != null);
    try testing.expect(std.mem.find(u8, second, "\"model\"") == null);
    try testing.expectEqual(2, app.toasts.count);
    try testing.expectEqualStrings(
        "Change model…: no subagent \"yw_run\"",
        app.toasts.list[1].text(),
    );
}

// reference: src/gui/app_ctxmenu.odin:154 (draw_ctx_menu: "Change model…" on a Ymir subagent row)
// and src/gui/app_subagent_model.odin:53 (subagent_model_open: palette picks for that subagent).
test "link: clicking Change model on a subagent menu sends subagents/set_model" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var host: FakeHost = try .init(testing.io);
    defer host.deinit(testing.io);
    var client: Client = try .init(gpa, testing.io, .{
        .name = "subagent-model-click-test",
        .timeout_ms = TIMEOUT_MS,
    });
    defer client.deinit();
    try client.connect(host.path());
    var peer = try host.server.accept(testing.io);
    defer peer.close(testing.io);
    client.served.insert(.@"subagents/set_model");

    var writer = peer.writer(testing.io, &.{});
    try writer.interface.writeAll("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}\n");

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var app: App = .init(gpa);
    defer app.deinit();
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1400, .height = 900 }, 1));
    defer t.deinit();

    try app.set_sessions(&.{.{ .id = "root", .title = "Root", .status = .idle }});
    try app.set_current("root");
    _ = app.load_subagents(&.{.{
        .session = "yw_run",
        .state = "running",
        .name = "Tune the model",
    }});
    try app.palette.fill(gpa, .{}, .{ .models = &.{.{
        .provider = "openai",
        .id = "gpt-5",
        .name = "OpenAI GPT",
    }} }, &.{});
    _ = try t.settle(ctx, &app);

    // Right-click the Ymir subagent row, then click "Change model…" in its context menu.
    const row_center = try Testing.center_of(ctx, "child_0_0");
    try t.push(.{ .mouse = .{ .button = .right, .action = .press, .position = row_center } });
    _ = try t.settle(ctx, &app);
    try testing.expect(ctx.find_tag("target_model") != null);
    try t.click_tag(ctx, "target_model");
    _ = try t.settle(ctx, &app);

    // Clicking "Change model…" opens the models palette targeting yw_run and asks for a load.
    try testing.expectEqual(.palette_load, std.meta.activeTag(app.intent));
    try testing.expectEqual(.models, app.palette.level);
    app.intent = .none;

    // Pick the first model in the open palette and run the link to send subagents/set_model.
    try t.press_key(.enter, .{});
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(.set_subagent_model, std.meta.activeTag(app.intent));
    try link.perform(&app, &client, arena.allocator(), .{ .id = "p1" });

    var rbuf: [4096]u8 = undefined;
    var reader = peer.reader(testing.io, &rbuf);
    const req = (try reader.interface.takeDelimiter('\n')) orelse return error.NoRequest;
    try testing.expect(std.mem.find(u8, req, "\"method\":\"subagents/set_model\"") != null);
    try testing.expect(std.mem.find(u8, req, "\"session\":\"yw_run\"") != null);
    try testing.expect(std.mem.find(u8, req, "\"model\":\"openai/gpt-5\"") != null);
    try testing.expectEqual(1, app.toasts.count);
    try testing.expectEqualStrings("yw_run → openai/gpt-5", app.toasts.list[0].text());
}

// no reference test: Zig GUI link cleanup_request dispatches x-ymir/subagents/cleanup
test "link: cleanup_request dispatches x-ymir/subagents/cleanup plan and discard results" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var host: FakeHost = try .init(testing.io);
    defer host.deinit(testing.io);
    var client: Client = try .init(gpa, testing.io, .{
        .name = "cleanup-test",
        .timeout_ms = TIMEOUT_MS,
    });
    defer client.deinit();
    try client.connect(host.path());
    var peer = try host.server.accept(testing.io);
    defer peer.close(testing.io);
    client.served.insert(.@"x-ymir/subagents/cleanup");

    var writer = peer.writer(testing.io, &.{});
    try writer.interface.writeAll(
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"plan\":[" ++
            "{\"run_id\":\"yw_1\",\"path\":\"/wt/1\",\"branch\":\"ymir/yw_1\"}]}}\n" ++
            "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"ended\":[\"yw_1\"],\"failed\":\"\"}}\n",
    );

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var app: App = .init(gpa);
    defer app.deinit();
    app.cleanup.open_subagent(.{ .id = "yw_1", .label = "lane", .needs_you = true });
    app.cleanup.start(.plan);
    app.cleanup_pending = app.cleanup.take_request();
    app.intent = .cleanup_request;

    try link.perform(&app, &client, arena.allocator(), .{ .root = "/repo" });
    try testing.expectEqual(
        @import("../layouts/overlays/CleanupDialog.zig").PlanState.ready,
        app.cleanup.plan_state,
    );
    try testing.expect(app.cleanup.plan_line_count > 0);

    app.cleanup.start(.discard);
    app.cleanup_pending = app.cleanup.take_request();
    app.intent = .cleanup_request;
    try link.perform(&app, &client, arena.allocator(), .{ .root = "/repo" });
    try testing.expectEqual(
        @import("../layouts/overlays/CleanupDialog.zig").JobState.done,
        app.cleanup.job_state,
    );

    var rbuf: [4096]u8 = undefined;
    var reader = peer.reader(testing.io, &rbuf);
    const req1 = try reader.interface.takeDelimiterExclusive('\n');
    reader.interface.toss(1);
    try testing.expect(std.mem.find(u8, req1, "\"method\":\"x-ymir/subagents/cleanup\"") != null);
    try testing.expect(std.mem.find(u8, req1, "\"action\":\"plan\"") != null);
    const req2 = try reader.interface.takeDelimiterExclusive('\n');
    reader.interface.toss(1);
    try testing.expect(std.mem.find(u8, req2, "\"action\":\"discard\"") != null);
}

// no reference test: Zig GUI link end_session trash calls x-ymir/session/trash and untrash undo
test "link: end_session trash calls x-ymir/session/trash and undo calls untrash" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var host: FakeHost = try .init(testing.io);
    defer host.deinit(testing.io);
    var client: Client = try .init(gpa, testing.io, .{
        .name = "trash-test",
        .timeout_ms = TIMEOUT_MS,
    });
    defer client.deinit();
    try client.connect(host.path());
    var peer = try host.server.accept(testing.io);
    defer peer.close(testing.io);
    client.served = .empty;
    client.served.insert(.@"session/close");
    client.served.insert(.@"x-ymir/session/trash");
    client.served.insert(.@"x-ymir/session/untrash");
    client.served.insert(.@"project/sessions");

    var writer = peer.writer(testing.io, &.{});
    try writer.interface.writeAll(
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"closed\":true,\"ended\":true}}\n" ++
            "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":" ++
            "{\"trashed\":true,\"trash_path\":\"/t\"}}\n" ++
            "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"sessions\":[]}}\n" ++
            "{\"jsonrpc\":\"2.0\",\"id\":4,\"result\":{\"restored\":true}}\n" ++
            "{\"jsonrpc\":\"2.0\",\"id\":5,\"result\":{\"sessions\":[{\"id\":\"s_9\"," ++
            "\"title\":\"Restored\",\"status\":\"idle\",\"last_seq\":0}]}}\n",
    );

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var app: App = .init(gpa);
    defer app.deinit();
    var taken: @import("../layouts/overlays/EndSession.zig").Taken = .{
        .session_bytes = undefined,
        .session_len = 3,
        .trash = true,
    };
    @memcpy(taken.session_bytes[0..3], "s_9");
    app.end_taken = taken;
    app.intent = .end_session;

    try link.perform(&app, &client, arena.allocator(), .{ .root = "/repo" });
    try testing.expectEqual(@as(u32, 0), app.session_count());
    try testing.expectEqual(@as(u32, 1), app.toasts.count);
    try testing.expectEqualStrings("Moved to Trash", app.toasts.items()[0].text());

    app.pending_undo = .{ .untrash_session = .{
        .dest = .from("s_9"),
        .orig = .from("/repo"),
    } };
    try link.perform(&app, &client, arena.allocator(), .{ .root = "/repo" });
    try testing.expectEqualStrings("", app.composer.notice());
    try testing.expectEqual(@as(u32, 1), app.session_count());
    try testing.expectEqualStrings("s_9", app.session_id(0));
    try testing.expectEqual(@as(u32, 2), app.toasts.count);
    try testing.expectEqualStrings("Session restored", app.toasts.items()[1].text());

    var rbuf: [4096]u8 = undefined;
    var reader = peer.reader(testing.io, &rbuf);
    const r1 = try reader.interface.takeDelimiterExclusive('\n');
    reader.interface.toss(1);
    try testing.expect(std.mem.find(u8, r1, "\"method\":\"session/close\"") != null);
    const r2 = try reader.interface.takeDelimiterExclusive('\n');
    reader.interface.toss(1);
    try testing.expect(std.mem.find(u8, r2, "\"method\":\"x-ymir/session/trash\"") != null);
    const r3 = try reader.interface.takeDelimiterExclusive('\n');
    reader.interface.toss(1);
    try testing.expect(std.mem.find(u8, r3, "\"method\":\"project/sessions\"") != null);
    const r4 = try reader.interface.takeDelimiterExclusive('\n');
    reader.interface.toss(1);
    try testing.expect(std.mem.find(u8, r4, "\"method\":\"x-ymir/session/untrash\"") != null);
    const r5 = try reader.interface.takeDelimiterExclusive('\n');
    reader.interface.toss(1);
    try testing.expect(std.mem.find(u8, r5, "\"method\":\"project/sessions\"") != null);
}

test "link: session/create never sends backend for antigravity model or driver" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var host: FakeHost = try .init(testing.io);
    defer host.deinit(testing.io);
    var client: Client = try .init(gpa, testing.io, .{
        .name = "backend-create-test",
        .timeout_ms = TIMEOUT_MS,
    });
    defer client.deinit();
    try client.connect(host.path());
    var peer = try host.server.accept(testing.io);
    defer peer.close(testing.io);
    client.served = .empty;
    client.served.insert(.@"session/create");
    client.served.insert(.@"session/subscribe");
    client.served.insert(.@"session/read");

    var writer = peer.writer(testing.io, &.{});
    try writer.interface.writeAll(
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"session\":\"s_ag\"}}\n" ++
            "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"last_seq\":0,\"snapshot\":{" ++
            "\"snapshot_seq\":0,\"session\":{\"id\":\"s_ag\"," ++
            "\"status\":\"idle\",\"last_seq\":0}}}}\n" ++
            "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"session\":{\"id\":\"s_ag\"," ++
            "\"status\":\"idle\",\"last_seq\":0}}}\n",
    );

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var app: App = .init(gpa);
    defer app.deinit();
    app.status.set_setting(.{ .key = "driver", .value = .{ .string = "antigravity" } });
    app.status.set_setting(.{ .key = "model", .value = .{ .string = "antigravity/default" } });
    app.intent = .create;

    try link.perform(&app, &client, arena.allocator(), .{ .root = "/repo" });
    try testing.expectEqualStrings("", app.composer.notice());

    var rbuf: [4096]u8 = undefined;
    var reader = peer.reader(testing.io, &rbuf);
    const r1 = try reader.interface.takeDelimiterExclusive('\n');
    try testing.expect(std.mem.find(u8, r1, "\"method\":\"session/create\"") != null);
    try testing.expect(std.mem.find(u8, r1, "\"backend\"") == null);
}

// no reference test: git grep -n -i retry a0301b53d -- src/gui (no failed-turn retry; user 12-02)
test "link: failed turn retry resends the same prompt and keeps the composer draft" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var host: FakeHost = try .init(testing.io);
    defer host.deinit(testing.io);
    var client: Client = try .init(gpa, testing.io, .{
        .name = "retry-turn-test",
        .timeout_ms = TIMEOUT_MS,
    });
    defer client.deinit();
    try client.connect(host.path());
    var peer = try host.server.accept(testing.io);
    defer peer.close(testing.io);
    client.served.insert(.@"turn/start");

    var writer = peer.writer(testing.io, &.{});
    try writer.interface.writeAll(
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"item\":\"i_1\",\"queued\":false,\"seq\":1}}\n",
    );

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_current("s_1");
    app.composer.set_text("unsent draft");
    const wire = ymir_client.wire;
    const snapshot = try std.json.parseFromSliceLeaky(wire.Snapshot, arena.allocator(),
        \\{"snapshot_seq":2,"session":{"id":"s_1","status":"idle","last_seq":2},
        \\"turn":{"id":"t1","status":"failed"},"items":[
        \\{"id":"u1","turn":"t1","kind":"user_message","status":"completed",
        \\"data":{"text":"fix the parser"}},
        \\{"id":"a1","turn":"t1","kind":"agent_message","status":"failed",
        \\"data":{"text":"","x-ymir/error":"500 Internal Server Error"}}]}
    , .{ .ignore_unknown_fields = true });
    try app.timeline.load(arena.allocator(), snapshot);
    app.intent = .{ .retry_turn = 0 };
    app.view.follow_requested = false;

    try link.perform(&app, &client, arena.allocator(), .{ .root = "/repo" });
    try testing.expectEqualStrings("", app.composer.notice());

    var rbuf: [4096]u8 = undefined;
    var reader = peer.reader(testing.io, &rbuf);
    const r1 = try reader.interface.takeDelimiterExclusive('\n');
    try testing.expect(std.mem.find(u8, r1, "\"method\":\"turn/start\"") != null);
    try testing.expect(std.mem.find(u8, r1, "\"session\":\"s_1\"") != null);
    try testing.expect(std.mem.find(u8, r1, "\"text\":\"fix the parser\"") != null);
    try testing.expectEqualStrings("unsent draft", app.composer.text());
    // Retry is a send of the user: a view scrolled up goes to the end.
    try testing.expect(app.view.follow_requested);
}

test "diff comment prompt: send_prompt submits turn/start without altering composer draft" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var host: FakeHost = try .init(testing.io);
    defer host.deinit(testing.io);
    var client: Client = try .init(gpa, testing.io, .{
        .name = "diff-comment-prompt-test",
        .timeout_ms = TIMEOUT_MS,
    });
    defer client.deinit();
    try client.connect(host.path());
    var peer = try host.server.accept(testing.io);
    defer peer.close(testing.io);
    client.served.insert(.@"turn/start");

    var writer = peer.writer(testing.io, &.{});
    try writer.interface.writeAll(
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"item\":\"i_1\",\"queued\":false,\"seq\":1}}\n",
    );

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_current("s_1");
    app.composer.set_text("unsent draft");
    try app.direct_prompt.appendSlice(
        gpa,
        "[Context #1] explain this\n\n<diff-ref file=\"a.zig\" lines=\"2-2\">\n-old\n</diff-ref>\n",
    );
    app.intent = .send_prompt;

    try link.perform(&app, &client, arena.allocator(), .{ .root = "/repo" });
    try testing.expectEqualStrings("", app.composer.notice());

    var rbuf: [4096]u8 = undefined;
    var reader = peer.reader(testing.io, &rbuf);
    const r1 = try reader.interface.takeDelimiterExclusive('\n');
    try testing.expect(std.mem.find(u8, r1, "\"method\":\"turn/start\"") != null);
    try testing.expect(std.mem.find(u8, r1, "\"session\":\"s_1\"") != null);
    try testing.expect(std.mem.find(u8, r1, "explain this") != null);
    try testing.expect(std.mem.find(u8, r1, "<diff-ref") != null);
    try testing.expectEqualStrings("unsent draft", app.composer.text());
    try testing.expectEqualStrings("", app.direct_prompt_text());
}

// no reference test: the first prompt of a new session must not wait for the catalog
test "link: a first prompt sends turn/start before the catalog, the read and the roster" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var host: FakeHost = try .init(testing.io);
    defer host.deinit(testing.io);
    var client: Client = try .init(gpa, testing.io, .{
        .name = "first-prompt-test",
        .timeout_ms = TIMEOUT_MS,
    });
    defer client.deinit();
    try client.connect(host.path());
    var peer = try host.server.accept(testing.io);
    defer peer.close(testing.io);
    client.served = .empty;
    inline for (.{
        .@"session/create", .@"session/subscribe", .@"project/sessions",
        .@"subagents/list", .@"model/list",        .@"session/read",
        .@"turn/start",
    }) |method| client.served.insert(method);

    // The model/list reply comes before the turn/start reply: the call keeps it for later.
    var writer = peer.writer(testing.io, &.{});
    try writer.interface.writeAll(
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"session\":\"s_1\"}}\n" ++
            "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"sessions\":[" ++
            "{\"id\":\"s_1\",\"status\":\"idle\",\"last_seq\":0}," ++
            "{\"id\":\"s_0\",\"status\":\"idle\",\"last_seq\":0}]}}\n" ++
            "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"last_seq\":0,\"snapshot\":{" ++
            "\"snapshot_seq\":0,\"session\":{\"id\":\"s_1\"," ++
            "\"status\":\"idle\",\"last_seq\":0}}}}\n" ++
            "{\"jsonrpc\":\"2.0\",\"id\":4,\"result\":{\"models\":[]}}\n" ++
            "{\"jsonrpc\":\"2.0\",\"id\":5,\"result\":" ++
            "{\"item\":\"i_1\",\"queued\":false,\"seq\":1}}\n" ++
            "{\"jsonrpc\":\"2.0\",\"id\":6,\"result\":{\"session\":{\"id\":\"s_1\"," ++
            "\"status\":\"idle\",\"last_seq\":0}}}\n" ++
            "{\"jsonrpc\":\"2.0\",\"id\":7,\"result\":{\"subagents\":[]}}\n" ++
            "{\"jsonrpc\":\"2.0\",\"id\":8,\"result\":{\"last_seq\":0,\"snapshot\":{" ++
            "\"snapshot_seq\":0,\"session\":{\"id\":\"s_0\"," ++
            "\"status\":\"idle\",\"last_seq\":0}}}}\n",
    );

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var app: App = .init(gpa);
    defer app.deinit();
    // The sidebar already shows s_0 with a subagent.
    const listed = [_]ymir_client.wire.SessionSummary{.{ .id = "s_0", .status = .idle }};
    const roster = [_]ymir_client.wire.SubagentInfo{.{ .session = "w_0", .state = "running" }};
    var page: link.SessionPage = .{ .sessions = &listed };
    page.rosters[0] = &roster;
    page.received[0] = true;
    try link.install_sessions(&app, &page);
    try testing.expectEqual(1, app.side.background.owner_count);

    try app.direct_prompt.appendSlice(gpa, "first");
    app.intent = .send_prompt;
    try link.perform(&app, &client, arena.allocator(), .{ .root = "/repo" });
    try testing.expectEqualStrings("s_1", app.current().?);
    try testing.expect(app.open_details != null);
    try testing.expectEqualStrings("", app.composer.notice());
    // The listing reads no roster per session, and s_0 keeps its subagent row.
    try testing.expectEqual(1, app.side.background.owner_count);
    try testing.expectEqualStrings("s_0", app.side.background.owners[0].get());

    // A frame with no intent finishes the open: the catalog, the session read, the roster.
    try link.perform(&app, &client, arena.allocator(), .{ .root = "/repo" });
    try testing.expectEqual(null, app.open_details);

    // A prompt during a sidebar open whose catalog is ready also goes out first.
    try open_now(&app, &client, arena.allocator(), "s_0");
    try writer.interface.writeAll(
        "{\"jsonrpc\":\"2.0\",\"id\":9,\"result\":{\"models\":[]}}\n" ++
            "{\"jsonrpc\":\"2.0\",\"id\":10,\"result\":" ++
            "{\"item\":\"i_2\",\"queued\":false,\"seq\":1}}\n" ++
            "{\"jsonrpc\":\"2.0\",\"id\":11,\"result\":{\"session\":{\"id\":\"s_0\"," ++
            "\"status\":\"idle\",\"last_seq\":0}}}\n" ++
            "{\"jsonrpc\":\"2.0\",\"id\":12,\"result\":{\"subagents\":[]}}\n",
    );
    try testing.expect(app.open_details != null);
    try app.direct_prompt.appendSlice(gpa, "second");
    app.intent = .send_prompt;
    try link.perform(&app, &client, arena.allocator(), .{ .root = "/repo" });
    try testing.expect(app.open_details != null);
    try testing.expectEqual(0, client.catalog_wait_ms().?);
    try link.perform(&app, &client, arena.allocator(), .{ .root = "/repo" });
    try testing.expectEqual(null, app.open_details);
    try testing.expectEqualStrings("", app.composer.notice());

    client.close_link();
    var rbuf: [4096]u8 = undefined;
    var reader = peer.reader(testing.io, &rbuf);
    const methods = [_][]const u8{
        "\"session/create\"",
        "\"project/sessions\"",
        "\"session/subscribe\"",
        "\"model/list\"",
        "\"turn/start\"",
        "\"session/read\"",
        "\"subagents/list\"",
        "\"session/subscribe\"",
        "\"model/list\"",
        "\"turn/start\"",
        "\"session/read\"",
        "\"subagents/list\"",
    };
    for (methods) |method| {
        const line = (try reader.interface.takeDelimiter('\n')) orelse
            return error.TestUnexpectedResult;
        try testing.expect(std.mem.find(u8, line, method) != null);
    }
    try testing.expectEqual(null, try reader.interface.takeDelimiter('\n'));
}

// Lesson sidebar-git-counts (the old app's docs/lessons/subagent-view/sidebar-git-counts.md): a
// subagent row counts the subagent's Diff view read (`vcs/diff` with the subagent), not its
// transcript, and a refresh that fails keeps the count, marked pending.
test "subagent diff: poll_subagent_diffs counts vcs/diff and keeps count on failure" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var host: FakeHost = try .init(testing.io);
    defer host.deinit(testing.io);
    var client: Client = try .init(gpa, testing.io, .{
        .name = "subagent-diff-git",
        .timeout_ms = TIMEOUT_MS,
    });
    defer client.deinit();
    try client.connect(host.path());
    const peer = try host.server.accept(testing.io);
    defer peer.close(testing.io);
    var writer = peer.writer(testing.io, &.{});
    try writer.interface.writeAll("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"diff\":\"\"," ++
        "\"worktree\":\"wt\",\"base\":\"main\",\"files\":[" ++
        "{\"path\":\"a.zig\",\"status\":\"modified\",\"added\":940,\"deleted\":33}," ++
        "{\"path\":\"a_test.zig\",\"status\":\"added\",\"is_test\":true,\"added\":9}]}}\n" ++
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"error\":{" ++
        "\"code\":-32603,\"message\":" ++
        "\"Git diff timed out.\"}}\n");
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_current("root");
    app.wall_ms = 1_800_000_000_000;
    try app.subagents.update(.{ .session = "w", .state = "running" });
    try link.poll_subagent_diffs(&app, &client, arena.allocator());
    var req_buf: [512]u8 = undefined;
    var peer_reader = peer.reader(testing.io, &req_buf);
    const req_line = try peer_reader.interface.takeDelimiterExclusive('\n');
    try testing.expect(std.mem.find(u8, req_line, "\"stats_only\":true") != null);
    const counts = app.subagent_diff.shown("w", false) orelse return error.TestExpectedCounts;
    try testing.expectEqual(949, counts.added);
    try testing.expectEqual(33, counts.deleted);
    try testing.expect(counts.ready and !counts.pending);
    // The next refresh fails: the count stays, marked pending.
    app.wall_ms += @import("../pages/chat/subagents/SubagentDiff.zig").REFRESH_MS;
    try link.poll_subagent_diffs(&app, &client, arena.allocator());
    const kept = app.subagent_diff.shown("w", false) orelse return error.CountDropped;
    try testing.expectEqual(949, kept.added);
    try testing.expectEqual(33, kept.deleted);
    try testing.expect(kept.ready and kept.pending);
}

fn subagent_questions(out: *std.Io.Writer, first: u32, end: u32) !void {
    for (first..end) |index| {
        if (index > first) try out.writeByte(',');
        try out.print(
            "{{\"id\":\"w_{d}\",\"kind\":\"user_message\",\"status\":\"completed\"," ++
                "\"data\":{{\"text\":\"Subagent Q {d}\"}}}}",
            .{ index, index },
        );
    }
}

test "subagent timeline: the tab opens with the auto tail and loads older items at the top" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var host: FakeHost = try .init(io);
    defer host.deinit(io);
    var client: Client = try .init(gpa, io, .{
        .name = "subagent-tail",
        .timeout_ms = TIMEOUT_MS,
    });
    defer client.deinit();
    try client.connect(host.path());
    var peer = try host.server.accept(io);
    defer peer.close(io);
    client.served.insert(.@"session/read");
    client.served.insert(.@"session/subscribe");
    client.served.insert(.@"session/unsubscribe");
    client.served.insert(.@"session/items");

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const scratch = arena.allocator();
    var replies: std.Io.Writer.Allocating = .init(scratch);
    try replies.writer.writeAll(
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"last_seq\":140,\"snapshot\":{" ++
            "\"snapshot_seq\":140,\"session\":{\"id\":\"w\",\"title\":\"Subagent\"," ++
            "\"status\":\"idle\",\"last_seq\":140},\"items\":[",
    );
    try subagent_questions(&replies.writer, 100, 140);
    try replies.writer.writeAll(
        "],\"history_cursor\":\"100\"}}}\n" ++
            "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"items\":[",
    );
    try subagent_questions(&replies.writer, 60, 100);
    try replies.writer.writeAll(
        "],\"next\":\"60\"}}\n" ++
            "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"last_seq\":1,\"snapshot\":{" ++
            "\"snapshot_seq\":1,\"session\":{\"id\":\"w2\",\"title\":\"W2\"," ++
            "\"status\":\"idle\",\"last_seq\":1},\"items\":[]}}}\n",
    );
    var writer = peer.writer(io, &.{});
    try writer.interface.writeAll(replies.written());

    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_current("root");
    try app.subagents.update(.{ .session = "w", .state = "done" });
    try app.subagents.update(.{ .session = "w2", .state = "done" });
    app.open_subagent(0);
    try link.perform(&app, &client, scratch, .{ .id = "project" });
    try settle_async_kind(&app, &client, scratch, .{ .id = "project" }, .session_subscribe);
    try testing.expectEqualStrings("", app.composer.notice());
    try testing.expectEqual(40, app.subagent_timeline.row_count());
    try testing.expectEqualStrings("100", app.subagent_timeline.history_cursor().?);

    var rbuf: [4096]u8 = undefined;
    var reader = peer.reader(io, &rbuf);
    const req1 = try reader.interface.takeDelimiterExclusive('\n');
    reader.interface.toss(1);
    try testing.expect(std.mem.find(u8, req1, "\"method\":\"session/subscribe\"") != null);
    try testing.expect(std.mem.find(u8, req1, "\"snapshot\":\"auto\"") != null);

    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .cells(100, 24));
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(app_file.Intent.none, app.intent);

    const pos = try Testing.center_of(ctx, "timeline");
    try t.push(.{ .wheel = .{ .position = pos, .delta = .{ .x = 0, .y = -1000 } } });
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(0, app.subagent_view.last_first);
    try testing.expectEqual(app_file.Intent{ .older_items = .subagent }, app.intent);
    try link.perform(&app, &client, scratch, .{ .id = "project" });
    try testing.expectEqualStrings("", app.composer.notice());
    try settle_async_kind(&app, &client, scratch, .{ .id = "project" }, .session_items);

    const req3 = try reader.interface.takeDelimiterExclusive('\n');
    reader.interface.toss(1);
    try testing.expect(std.mem.find(u8, req3, "\"method\":\"session/items\"") != null);
    try testing.expect(std.mem.find(u8, req3, "\"session\":\"w\"") != null);
    try testing.expect(std.mem.find(u8, req3, "\"before\":\"100\"") != null);
    try testing.expectEqual(80, app.subagent_timeline.row_count());
    try testing.expectEqual(0, app.timeline.row_count());
    try testing.expectEqualStrings("60", app.subagent_timeline.history_cursor().?);
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(40, app.subagent_view.line_at(app.subagent_view.last_first).row);
    try testing.expect(std.mem.find(u8, t.recorded(), "Subagent Q 100") != null);

    // A host without session/items still gets a full subagent snapshot.
    client.served.remove(.@"session/items");
    app.open_subagent(1);
    try link.perform(&app, &client, scratch, .{ .id = "project" });
    try testing.expectEqualStrings("", app.composer.notice());
    try settle_async_kind(&app, &client, scratch, .{ .id = "project" }, .session_subscribe);
    const req3_sub = try reader.interface.takeDelimiterExclusive('\n');
    reader.interface.toss(1);
    try testing.expect(std.mem.find(u8, req3_sub, "\"method\":\"session/subscribe\"") != null);
    try testing.expect(std.mem.find(u8, req3_sub, "\"snapshot\":\"full\"") != null);
}

test "link: failed older-page fetch retries on a timer with bounded backoff and a cap" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const prev_log = quiet_warnings();
    defer testing.log_level = prev_log;
    const gpa = testing.allocator;
    const io = testing.io;
    var host: FakeHost = try .init(io);
    defer host.deinit(io);
    var client: Client = try .init(gpa, io, .{
        .name = "older-retry",
        .timeout_ms = TIMEOUT_MS,
    });
    defer client.deinit();
    try client.connect(host.path());
    var peer = try host.server.accept(io);
    defer peer.close(io);
    client.served.insert(.@"session/items");

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const scratch = arena.allocator();

    // 1 initial attempt + 5 timed retries fail; then one scroll-away + return succeeds.
    var replies: std.Io.Writer.Allocating = .init(scratch);
    for (1..7) |id| {
        try replies.writer.print(
            "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"error\":{{\"code\":-32603," ++
                "\"message\":\"temporary failure\"}}}}\n",
            .{id},
        );
    }
    try replies.writer.writeAll("{\"jsonrpc\":\"2.0\",\"id\":7,\"result\":{\"items\":[");
    try subagent_questions(&replies.writer, 60, 100);
    try replies.writer.writeAll(
        "],\"next\":\"60\"}}\n" ++
            "{\"jsonrpc\":\"2.0\",\"id\":8,\"error\":{\"code\":-32603," ++
            "\"message\":\"temporary failure\"}}\n" ++
            "{\"jsonrpc\":\"2.0\",\"id\":9,\"result\":{\"items\":[",
    );
    try subagent_questions(&replies.writer, 20, 60);
    try replies.writer.writeAll("],\"next\":\"20\"}}\n");
    var writer = peer.writer(io, &.{});
    try writer.interface.writeAll(replies.written());

    var snap_json: std.Io.Writer.Allocating = .init(scratch);
    try snap_json.writer.writeAll(
        "{\"snapshot_seq\":140,\"session\":{\"id\":\"s_r\",\"status\":\"idle\"," ++
            "\"last_seq\":140},\"items\":[",
    );
    try subagent_questions(&snap_json.writer, 100, 140);
    try snap_json.writer.writeAll("],\"history_cursor\":\"100\"}");
    const snap = try std.json.parseFromSliceLeaky(
        ymir_client.wire.Snapshot,
        scratch,
        snap_json.written(),
        .{ .ignore_unknown_fields = true },
    );

    var app: App = .init(gpa);
    defer app.deinit();
    try app.reserve_session("s_r");
    try app.load_current(scratch, "s_r", &snap, .existing);

    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .cells(100, 24));
    defer t.deinit();
    t.frame_ms = 0;
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(app_file.Intent.none, app.intent);

    // Arrival at top triggers the initial fetch, which fails.
    const pos = try Testing.center_of(ctx, "timeline");
    try t.push(.{ .wheel = .{ .position = pos, .delta = .{ .x = 0, .y = -1000 } } });
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(app_file.Intent{ .older_items = .session }, app.intent);
    try link.perform(&app, &client, scratch, .{ .id = "project" });
    try settle_async_kind(&app, &client, scratch, .{ .id = "project" }, .session_items);
    try testing.expectEqual(40, app.timeline.row_count());

    // The user build shows no notice for a read that failed: the timeline tells about it.
    app.composer.notice_policy = .release;
    app.composer.clear_notice();

    // Bounded exponential backoff: 1s, 2s, 4s, 8s, 16s without scrolling away.
    const delays = [_]u64{ 1000, 2000, 4000, 8000, 16_000 };
    for (delays) |delay| {
        _ = try t.settle(ctx, &app);
        try testing.expectEqual(app_file.Intent.none, app.intent);
        t.clock_ms += delay - 1;
        _ = try t.settle(ctx, &app);
        try testing.expectEqual(app_file.Intent.none, app.intent);
        t.clock_ms += 1;
        _ = try t.settle(ctx, &app);
        try testing.expectEqual(app_file.Intent{ .older_items = .session }, app.intent);
        try link.perform(&app, &client, scratch, .{ .id = "project" });
        try settle_async_kind(&app, &client, scratch, .{ .id = "project" }, .session_items);
    }

    // Retry cap reached: staying at the top no longer schedules retries.
    _ = try t.settle(ctx, &app);
    try testing.expectEqualStrings("", app.composer.notice());
    try testing.expectEqual(0, app.toasts.count);
    t.clock_ms += 60_000;
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(app_file.Intent.none, app.intent);

    // Scrolling away and returning to the top starts a fresh fetch that succeeds.
    try t.push(.{ .wheel = .{ .position = pos, .delta = .{ .x = 0, .y = 10 } } });
    _ = try t.settle(ctx, &app);
    try t.push(.{ .wheel = .{ .position = pos, .delta = .{ .x = 0, .y = -1000 } } });
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(app_file.Intent{ .older_items = .session }, app.intent);
    try link.perform(&app, &client, scratch, .{ .id = "project" });
    try settle_async_kind(&app, &client, scratch, .{ .id = "project" }, .session_items);
    try testing.expectEqual(80, app.timeline.row_count());
    try testing.expectEqualStrings("60", app.timeline.history_cursor().?);

    // A timed retry that succeeds prepends the page without scrolling away.
    _ = try t.settle(ctx, &app);
    try t.push(.{ .wheel = .{ .position = pos, .delta = .{ .x = 0, .y = -1000 } } });
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(app_file.Intent{ .older_items = .session }, app.intent);
    try link.perform(&app, &client, scratch, .{ .id = "project" });
    try settle_async_kind(&app, &client, scratch, .{ .id = "project" }, .session_items);
    try testing.expectEqual(80, app.timeline.row_count());
    _ = try t.settle(ctx, &app);
    t.clock_ms += 1000;
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(app_file.Intent{ .older_items = .session }, app.intent);
    try link.perform(&app, &client, scratch, .{ .id = "project" });
    try settle_async_kind(&app, &client, scratch, .{ .id = "project" }, .session_items);
    try testing.expectEqual(120, app.timeline.row_count());
    try testing.expectEqualStrings("20", app.timeline.history_cursor().?);
}

fn settle_async_kind(
    app: *App,
    client: *Client,
    arena: std.mem.Allocator,
    project: link.Project,
    kind: ymir_client.client.AsyncKind,
) !void {
    for (0..OPEN_FRAMES_MAX) |_| {
        _ = try link.drain_async(app, client, arena, project);
        if (!client.has_async(kind)) return;
        const handle = client.wait_handle() orelse return error.NotConnected;
        _ = try ymir_client.Wake.wait_ready(handle, TIMEOUT_MS);
    }
    return error.Timeout;
}

fn push_turn_usage(
    app: *App,
    scratch: std.mem.Allocator,
    session: []const u8,
    seq: i64,
    cache_read: i64,
    cache_write: i64,
) !void {
    const json = try std.fmt.allocPrint(
        scratch,
        "{{\"session\":\"{s}\",\"seq\":{d},\"type\":\"turn.completed\"," ++
            "\"data\":{{\"status\":\"completed\",\"usage\":{{\"input\":10,\"output\":20," ++
            "\"cache_read\":{d},\"cache_write\":{d},\"cost\":0}}}}}}",
        .{ session, seq, cache_read, cache_write },
    );
    const event = try std.json.parseFromSliceLeaky(ymir_client.wire.Event, scratch, json, .{});
    _ = try link.apply(app, scratch, .{ .event = event });
}

test "link: F97 prompt cache loss toast fires once after 3 rewrites" {
    const toasts_file = @import("../layouts/shell/toasts.zig");
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    var app: App = .init(testing.allocator);
    defer app.deinit();
    try app.set_sessions(&.{
        .{ .id = "s_alpha", .title = "Alpha", .status = .idle },
        .{ .id = "s_untitled", .title = "", .status = .idle },
        .{ .id = "s_healthy", .title = "Healthy", .status = .idle },
    });
    try app.set_current("s_alpha");
    app.toasts.live_ms = 1000;

    // Cold start writes > 40k: not a cache loss.
    try push_turn_usage(&app, scratch, "s_alpha", 1, 0, 60_000);
    try testing.expectEqual(0, app.toasts.count);
    // Miss 1 and miss 2: below ALERT_MISSES (3).
    try push_turn_usage(&app, scratch, "s_alpha", 2, 10_000, 50_000);
    try push_turn_usage(&app, scratch, "s_alpha", 3, 5_000, 50_000);
    try testing.expectEqual(0, app.toasts.count);
    // Miss 3: fires toast once with Odin text and 30s lifetime.
    try push_turn_usage(&app, scratch, "s_alpha", 4, 0, 50_000);
    try testing.expectEqual(1, app.toasts.count);
    try testing.expectEqual(toasts_file.Kind.info, app.toasts.items()[0].kind);
    try testing.expectEqual(31_000, app.toasts.items()[0].until_ms);
    try testing.expectEqualStrings(
        "Alpha is losing its prompt cache: 3 rewrites; monetary waste unknown",
        app.toasts.items()[0].text(),
    );
    // Miss 4 in same session: never fires a second time.
    try push_turn_usage(&app, scratch, "s_alpha", 5, 0, 50_000);
    try testing.expectEqual(1, app.toasts.count);

    // Untitled session falls back to "This session".
    app.timeline.clear();
    try app.set_current("s_untitled");
    app.toasts.live_ms = 2000;
    try push_turn_usage(&app, scratch, "s_untitled", 1, 0, 60_000);
    try push_turn_usage(&app, scratch, "s_untitled", 2, 0, 50_000);
    try push_turn_usage(&app, scratch, "s_untitled", 3, 0, 50_000);
    try push_turn_usage(&app, scratch, "s_untitled", 4, 0, 50_000);
    try testing.expectEqual(2, app.toasts.count);
    try testing.expectEqualStrings(
        "This session is losing its prompt cache: 3 rewrites; monetary waste unknown",
        app.toasts.items()[1].text(),
    );

    // Negative cases: cache hits (cache_read * 2 >= prev total) and small writes (<= 40k).
    app.timeline.clear();
    try app.set_current("s_healthy");
    try push_turn_usage(&app, scratch, "s_healthy", 1, 0, 60_000);
    try push_turn_usage(&app, scratch, "s_healthy", 2, 50_000, 50_000);
    try push_turn_usage(&app, scratch, "s_healthy", 3, 0, 40_000);
    try push_turn_usage(&app, scratch, "s_healthy", 4, 0, 40_000);
    try push_turn_usage(&app, scratch, "s_healthy", 5, 0, 40_000);
    try testing.expectEqual(2, app.toasts.count);
}

test "link: live session events clear agent_exited while exit events keep it" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const scratch = arena_state.allocator();

    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_sessions(&.{
        .{ .id = "s_1", .title = "One", .status = .idle },
        .{ .id = "s_other", .title = "Other", .status = .idle },
    });
    try app.set_current("s_1");

    const exit_ev = try std.json.parseFromSliceLeaky(
        ymir_client.wire.Event,
        scratch,
        "{\"session\":\"s_1\",\"type\":\"status.updated\"," ++
            "\"data\":{\"busy\":false,\"x-ymir/exit\":{\"code\":1}}}",
        .{},
    );
    try testing.expectEqual(
        ymir_client.timeline.Change.applied,
        try link.apply(&app, scratch, .{ .event = exit_ev }),
    );
    try testing.expect(app.agent_exited);

    // Another session's live event does not clear the current session's exited state.
    const other_turn = try std.json.parseFromSliceLeaky(
        ymir_client.wire.Event,
        scratch,
        "{\"session\":\"s_other\",\"type\":\"turn.started\",\"seq\":1," ++
            "\"data\":{\"id\":\"t_0\",\"status\":\"running\"}}",
        .{},
    );
    _ = try link.apply(&app, scratch, .{ .event = other_turn });
    try testing.expect(app.agent_exited);

    // status.updated without x-ymir/exit clears agent_exited.
    const status_ok = try std.json.parseFromSliceLeaky(
        ymir_client.wire.Event,
        scratch,
        "{\"session\":\"s_1\",\"type\":\"status.updated\",\"data\":{\"busy\":false}}",
        .{},
    );
    _ = try link.apply(&app, scratch, .{ .event = status_ok });
    try testing.expect(!app.agent_exited);

    // status.updated with busy=true clears agent_exited.
    _ = try link.apply(&app, scratch, .{ .event = exit_ev });
    try testing.expect(app.agent_exited);
    const status_busy = try std.json.parseFromSliceLeaky(
        ymir_client.wire.Event,
        scratch,
        "{\"session\":\"s_1\",\"type\":\"status.updated\",\"data\":{\"busy\":true}}",
        .{},
    );
    _ = try link.apply(&app, scratch, .{ .event = status_busy });
    try testing.expect(!app.agent_exited);

    // turn.started for the current session clears agent_exited; stale seq does not.
    _ = try link.apply(&app, scratch, .{ .event = exit_ev });
    try testing.expect(app.agent_exited);
    app.timeline.last_seq = 5;
    const stale_turn = try std.json.parseFromSliceLeaky(
        ymir_client.wire.Event,
        scratch,
        "{\"session\":\"s_1\",\"type\":\"turn.started\",\"seq\":5," ++
            "\"data\":{\"id\":\"t_1\",\"status\":\"running\"}}",
        .{},
    );
    try testing.expectEqual(
        ymir_client.timeline.Change.ignored,
        try link.apply(&app, scratch, .{ .event = stale_turn }),
    );
    try testing.expect(app.agent_exited);

    const live_turn = try std.json.parseFromSliceLeaky(
        ymir_client.wire.Event,
        scratch,
        "{\"session\":\"s_1\",\"type\":\"turn.started\",\"seq\":6," ++
            "\"data\":{\"id\":\"t_2\",\"status\":\"running\"}}",
        .{},
    );
    try testing.expectEqual(
        ymir_client.timeline.Change.applied,
        try link.apply(&app, scratch, .{ .event = live_turn }),
    );
    try testing.expect(!app.agent_exited);
}

test "link: restarting the current exited session re-subscribes and clears agent_exited" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var host: FakeHost = try .init(io);
    defer host.deinit(io);

    var client: Client = try .init(gpa, io, .{ .name = "link-test", .timeout_ms = TIMEOUT_MS });
    defer client.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try client.connect(host.path());
    var peer = try host.server.accept(io);
    defer peer.close(io);

    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_sessions(&.{.{ .id = "s_1", .title = "One", .status = .idle }});
    try app.set_current("s_1");
    app.agent_exited = true;

    const open_replies =
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"last_seq\":3,\"snapshot\":" ++
        "{\"session\":{\"id\":\"s_1\",\"title\":\"One\",\"status\":\"idle\",\"last_seq\":3}," ++
        "\"items\":[],\"snapshot_seq\":3,\"subagents\":[]}}}\n";
    var writer = peer.writer(io, &.{});
    try writer.interface.writeAll(open_replies);

    // The .open of the current session re-subscribes; the frame of the reply clears
    // agent_exited and begins model/list (a session-scoped RPC that starts the runner).
    app.intent = .{ .open = 0 };
    try link.perform(&app, &client, arena, .{ .id = "p_1" });
    try settle_open(&app, &client, arena);
    try testing.expect(!app.agent_exited);
    try testing.expect(app.open_details != null);

    // The frames take the model/list reply; the next perform finishes with session/read.
    try writer.interface.writeAll("{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"models\":[]}}\n");
    try settle_catalog(&app, &client, arena);
    app.grammars.settle_project(app.project_root());
    try writer.interface.writeAll(
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"session\":" ++
            "{\"id\":\"s_1\",\"title\":\"One\"," ++
            "\"status\":\"idle\",\"last_seq\":3},\"settings\":[],\"stats\":{}}}\n" ++
            "{\"jsonrpc\":\"2.0\",\"id\":4,\"result\":{\"settings\":[]}}\n" ++
            "{\"jsonrpc\":\"2.0\",\"id\":5,\"result\":{\"subagents\":[]}}\n",
    );
    try link.perform(&app, &client, arena, .{ .id = "p_1" });
    try testing.expect(app.open_details == null);

    var req_buf: [2048]u8 = undefined;
    var reader = peer.reader(io, &req_buf);
    // A line is checked before the next read: that read may move the buffered bytes.
    try expect_request(&reader.interface, &.{"\"method\":\"session/subscribe\""});
    try expect_request(&reader.interface, &.{ "\"method\":\"model/list\"", "\"session\":\"s_1\"" });
    try expect_request(&reader.interface, &.{"\"method\":\"session/read\""});
    try expect_request(&reader.interface, &.{"\"method\":\"settings/read\""});
    try expect_request(&reader.interface, &.{"\"method\":\"subagents/list\""});

    // An unlisted current session (not in app.sessions) restarts via .restart_session.
    try app.set_current("s_unlisted");
    app.agent_exited = true;
    try writer.interface.writeAll(
        "{\"jsonrpc\":\"2.0\",\"id\":6,\"result\":{\"last_seq\":1,\"snapshot\":" ++
            "{\"session\":{\"id\":\"s_unlisted\",\"title\":\"Unlisted\",\"status\":\"idle\"," ++
            "\"last_seq\":1},\"items\":[],\"snapshot_seq\":1,\"subagents\":[]}}}\n",
    );
    app.intent = .restart_session;
    try link.perform(&app, &client, arena, .{ .id = "p_1" });
    try settle_open(&app, &client, arena);
    try testing.expectEqualStrings("", app.composer.notice());
    try testing.expect(!app.agent_exited);
    try testing.expect(app.open_details != null);
    try writer.interface.writeAll("{\"jsonrpc\":\"2.0\",\"id\":7,\"result\":{\"models\":[]}}\n");
    try settle_catalog(&app, &client, arena);
    try writer.interface.writeAll(
        "{\"jsonrpc\":\"2.0\",\"id\":8,\"result\":{\"session\":{\"id\":\"s_unlisted\"," ++
            "\"title\":\"Unlisted\",\"status\":\"idle\",\"last_seq\":1}," ++
            "\"settings\":[],\"stats\":{}}}\n" ++
            "{\"jsonrpc\":\"2.0\",\"id\":9,\"result\":{\"settings\":[]}}\n" ++
            "{\"jsonrpc\":\"2.0\",\"id\":10,\"result\":{\"subagents\":[]}}\n",
    );
    try link.perform(&app, &client, arena, .{ .id = "p_1" });
    try testing.expect(app.open_details == null);
    try expect_request(&reader.interface, &.{"\"method\":\"session/subscribe\""});
    try expect_request(&reader.interface, &.{
        "\"method\":\"model/list\"",
        "\"session\":\"s_unlisted\"",
    });
    try expect_request(&reader.interface, &.{"\"method\":\"session/read\""});
    try expect_request(&reader.interface, &.{"\"method\":\"settings/read\""});
    try expect_request(&reader.interface, &.{"\"method\":\"subagents/list\""});
}

/// Reads the next request line and checks that it holds each field.
fn expect_request(reader: *std.Io.Reader, fields: []const []const u8) !void {
    const line = try reader.takeDelimiter('\n') orelse return error.EndOfStream;
    for (fields) |field| try testing.expect(std.mem.find(u8, line, field) != null);
}

test "link: an opened folder keeps the subagent rows of the left session" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var host: FakeHost = try .init(io);
    defer host.deinit(io);
    try host.dir.dir.createDirPath(io, "a");
    try host.dir.dir.createDirPath(io, "b");
    const tmp_root = std.fs.path.dirname(host.path()) orelse return error.TestUnexpectedResult;
    var a_buffer: [256]u8 = undefined;
    const root_a = try std.mem.print(&a_buffer, "{s}/a", .{tmp_root});
    var b_buffer: [256]u8 = undefined;
    const root_b = try std.mem.print(&b_buffer, "{s}/b", .{tmp_root});

    var client: Client = try .init(gpa, io, .{ .name = "side-roster", .timeout_ms = TIMEOUT_MS });
    defer client.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try client.connect(host.path());
    client.served.insert(.@"project/sessions");
    client.served.insert(.@"subagents/list");
    var peer = try host.server.accept(io);
    defer peer.close(io);
    // Folder b lists one session with no subagents; the left session s_a runs 2 subagents.
    var writer = peer.writer(io, &.{});
    try writer.interface.writeAll(
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"sessions\":[" ++
            "{\"id\":\"s_b\",\"status\":\"idle\"}]}}\n" ++
            "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{}}\n" ++
            "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"subagents\":[" ++
            "{\"session\":\"w_1\",\"state\":\"running\"}," ++
            "{\"session\":\"w_2\",\"state\":\"running\"}]}}\n",
    );

    var app: App = .init(gpa);
    defer app.deinit();
    app.set_project_root(root_a);
    app.set_project("a");
    const page: link.SessionPage = .{ .sessions = &.{.{ .id = "s_a", .status = .running }} };
    try link.install_sessions(&app, &page);
    try app.set_current("s_a");
    try app.subagents.update(.{ .session = "w_1", .state = "running" });
    try app.subagents.update(.{ .session = "w_2", .state = "running" });
    const open_row = app.find_session("s_a") orelse return error.TestUnexpectedResult;
    try testing.expectEqual(2, app.subagent_rows(open_row).count);

    try testing.expect(link.open_folder(&app, &client, arena, root_b));
    try testing.expectEqualStrings("", app.composer.notice());
    const row = app.find_session("s_a") orelse return error.TestUnexpectedResult;
    try testing.expect(!app.is_current(row));
    try testing.expectEqual(2, app.subagent_rows(row).count);
    try testing.expectEqual(0, app.subagent_counts(row).more);
}

test "link: load_project_draft starts async model/list with full timeout and applies on read" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var host = try FakeHost.init(io);
    defer host.deinit(io);

    var client: Client = try .init(gpa, io, .{ .name = "draft-async", .timeout_ms = 30_000 });
    defer client.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try client.connect(host.path());
    client.served.insert(.@"settings/read");
    client.served.insert(.@"model/list");
    var peer = try host.server.accept(io);
    defer peer.close(io);

    var writer = peer.writer(io, &.{});
    try writer.interface.writeAll(
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"settings\":[" ++
            "{\"key\":\"model\",\"value\":\"antigravity/gemini-4-neon-high\"," ++
            "\"scope\":\"global\"}]}}\n",
    );

    var app: App = .init(gpa);
    defer app.deinit();
    // Simulate HostConnection.activate's short 5 s attach deadline: load_project_draft must
    // not block on model/list or give the async catalog the short attach deadline.
    client.deadline = .{ .duration = .{ .raw = .fromMilliseconds(200), .clock = .awake } };
    client.deadline = client.deadline.?.toDeadline(io);
    defer client.deadline = null;

    try link.load_project_draft(&app, &client, arena, .{ .id = "p_1" });
    try testing.expectEqualStrings("", app.composer.notice());
    try testing.expect(client.catalog_id != null);
    const wait_ms = client.catalog_wait_ms() orelse return error.TestUnexpectedResult;
    try testing.expect(wait_ms > 1_000);

    // Reply arrives later; read_connected installs the catalog without timing out.
    try writer.interface.writeAll(
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"models\":[" ++
            "{\"provider\":\"antigravity\",\"id\":\"gemini-4-neon-high\"," ++
            "\"name\":\"Gemini 4 Neon (High)\",\"context_window\":1000000}]}}\n",
    );
    client.deadline = null;
    try testing.expect(try read_ready(&app, &client, arena, .{ .id = "p_1" }));
    try testing.expect(client.catalog_id == null);
    try testing.expectEqualStrings("", app.composer.notice());
    try testing.expectEqualStrings("Gemini 4 Neon (High)", app.status.model_chip_name());
}

test "link: palette_load reuses an in-flight project model/list without sending a duplicate" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var host = try FakeHost.init(io);
    defer host.deinit(io);

    var client: Client = try .init(gpa, io, .{ .name = "draft-dedup", .timeout_ms = TIMEOUT_MS });
    defer client.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try client.connect(host.path());
    client.served.insert(.@"settings/read");
    client.served.insert(.@"model/list");
    var peer = try host.server.accept(io);
    defer peer.close(io);

    var writer = peer.writer(io, &.{});
    try writer.interface.writeAll(
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"settings\":[" ++
            "{\"key\":\"model\",\"value\":\"fake/one\",\"scope\":\"global\"}]}}\n" ++
            "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"models\":[" ++
            "{\"provider\":\"fake\",\"id\":\"one\"," ++
            "\"name\":\"Fake One\",\"context_window\":200000}]}}\n",
    );

    var app: App = .init(gpa);
    defer app.deinit();
    try link.load_project_draft(&app, &client, arena, .{ .id = "p_1" });
    try testing.expect(client.catalog_id != null);

    // Palette opens while the project catalog is still in flight: reuses id 2 without blocking
    // or sending id 3, and read_connected applies the reply when it arrives.
    app.intent = .palette_load;
    try link.perform(&app, &client, arena, .{ .id = "p_1" });
    try testing.expect(client.catalog_id != null);
    try testing.expect(try read_ready(&app, &client, arena, .{ .id = "p_1" }));
    try testing.expect(client.catalog_id == null);
    try testing.expect(app.palette.loaded);
    try testing.expectEqualStrings("", app.composer.notice());
    try testing.expectEqualStrings("Fake One", app.status.model_chip_name());

    var req_buf: [2048]u8 = undefined;
    var reader = peer.reader(io, &req_buf);
    const req1 = try reader.interface.takeDelimiter('\n') orelse return error.EndOfStream;
    const req2 = try reader.interface.takeDelimiter('\n') orelse return error.EndOfStream;
    try testing.expect(std.mem.find(u8, req1, "\"method\":\"settings/read\"") != null);
    try testing.expect(std.mem.find(u8, req2, "\"method\":\"model/list\"") != null);
    try testing.expectEqual(@as(i64, 3), client.next_id);
}

test "link: list_paths retries root session when subagent files/find returns no such session" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const prev_log = quiet_warnings();
    defer testing.log_level = prev_log;
    const gpa = testing.allocator;
    const io = testing.io;
    var host = try FakeHost.init(io);
    defer host.deinit(io);

    var client: Client = try .init(gpa, io, .{ .name = "files-retry", .timeout_ms = TIMEOUT_MS });
    defer client.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try client.connect(host.path());
    client.served.insert(.@"x-ymir/files/find");
    var peer = try host.server.accept(io);
    defer peer.close(io);

    var writer = peer.writer(io, &.{});
    try writer.interface.writeAll(
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32000," ++
            "\"message\":\"no such session\",\"data\":{\"kind\":\"not_found\"}}}\n" ++
            "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"paths\":[\"src/main.zig\"," ++
            "\"README.md\"],\"backend\":\"builtin\"}}\n",
    );

    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_sessions(&.{.{ .id = "root", .title = "Root", .status = .idle }});
    try app.set_current("root");
    _ = app.load_subagents(&.{.{ .session = "yw_done", .state = "done", .name = "Reviewer" }});
    app.open_subagent(0);
    try testing.expectEqualStrings("yw_done", app.files_session().?);
    app.files.result = .loading;
    app.intent = .list_paths;

    try link.perform(&app, &client, arena, .{ .id = "p_1" });
    try testing.expectEqual(@as(u32, 2), app.files.result.ready);
    try testing.expectEqualStrings("", app.composer.notice());

    var req_buf: [2048]u8 = undefined;
    var reader = peer.reader(io, &req_buf);
    const req1 = try reader.interface.takeDelimiter('\n') orelse return error.EndOfStream;
    const req2 = try reader.interface.takeDelimiter('\n') orelse return error.EndOfStream;
    try testing.expect(std.mem.find(u8, req1, "\"method\":\"x-ymir/files/find\"") != null);
    try testing.expect(std.mem.find(u8, req1, "\"session\":\"yw_done\"") != null);
    try testing.expect(std.mem.find(u8, req2, "\"method\":\"x-ymir/files/find\"") != null);
    try testing.expect(std.mem.find(u8, req2, "\"session\":\"root\"") != null);
}

test "link: list_paths keeps remote refusal local on subagent and root and propagates closed link" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const prev_log = quiet_warnings();
    defer testing.log_level = prev_log;
    const gpa = testing.allocator;
    const io = testing.io;
    var host = try FakeHost.init(io);
    defer host.deinit(io);

    var client: Client = try .init(gpa, io, .{ .name = "files-fail", .timeout_ms = TIMEOUT_MS });
    defer client.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try client.connect(host.path());
    client.served.insert(.@"x-ymir/files/find");
    var peer = try host.server.accept(io);
    var peer_open = true;
    defer if (peer_open) peer.close(io);

    var writer = peer.writer(io, &.{});
    try writer.interface.writeAll(
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32000," ++
            "\"message\":\"no such session\",\"data\":{\"kind\":\"not_found\"}}}\n" ++
            "{\"jsonrpc\":\"2.0\",\"id\":2,\"error\":{\"code\":-32000," ++
            "\"message\":\"search refused\",\"data\":{\"kind\":\"internal\"}}}\n",
    );

    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_sessions(&.{.{ .id = "root", .title = "Root", .status = .idle }});
    try app.set_current("root");
    _ = app.load_subagents(&.{.{ .session = "yw_done", .state = "done", .name = "Reviewer" }});
    app.open_subagent(0);
    app.files.result = .loading;
    app.intent = .list_paths;

    try link.perform(&app, &client, arena, .{ .id = "p_1" });
    try testing.expectEqual(.refused, app.files.result.failed);
    try testing.expectEqualStrings("", app.composer.notice());

    // Lost links still propagate to the loop so reconnect runs.
    peer.close(io);
    peer_open = false;
    app.files.result = .loading;
    app.intent = .list_paths;
    try testing.expectError(error.Closed, link.perform(&app, &client, arena, .{ .id = "p_1" }));
    try testing.expectEqual(.unavailable, app.files.result.failed);
}

test "link: notice policy hides background errors in release and formats subagent origin" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const prev_log = quiet_warnings();
    defer testing.log_level = prev_log;
    const gpa = testing.allocator;
    const io = testing.io;
    var host = try FakeHost.init(io);
    defer host.deinit(io);

    var client: Client = try .init(gpa, io, .{ .name = "notice-policy", .timeout_ms = TIMEOUT_MS });
    defer client.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try client.connect(host.path());
    client.served.insert(.@"x-ymir/subagents/limits");
    client.served.insert(.@"session/create");
    client.served.insert(.@"session/update");
    var peer = try host.server.accept(io);
    defer peer.close(io);

    var writer = peer.writer(io, &.{});
    try writer.interface.writeAll(
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32000," ++
            "\"message\":\"limits unavailable\",\"data\":{\"kind\":\"internal\"}}}\n" ++
            "{\"jsonrpc\":\"2.0\",\"id\":2,\"error\":{\"code\":-32000," ++
            "\"message\":\"session s_1 is busy\",\"data\":{\"kind\":\"busy\"}}}\n" ++
            "{\"jsonrpc\":\"2.0\",\"id\":3,\"error\":{\"code\":-32000," ++
            "\"message\":\"no such session\",\"data\":{\"kind\":\"not_found\"}}}\n" ++
            "{\"jsonrpc\":\"2.0\",\"id\":4,\"error\":{\"code\":-32000," ++
            "\"message\":\"limits unavailable\",\"data\":{\"kind\":\"internal\"}}}\n",
    );

    var app: App = .init(gpa);
    defer app.deinit();
    app.composer.notice_policy = .release;

    // 1. Background RPC failure under release policy stays out of the composer banner.
    try link.sync_limits(&app, &client, arena);
    try testing.expectEqualStrings("", app.composer.notice());
    try link.report_with(
        &app,
        &client,
        .background,
        .main,
        .{ .method = .@"subagents/list" },
        error.Remote,
    );
    try testing.expectEqualStrings("", app.composer.notice());

    // 2. User-action failure under release policy shows readable copy with no raw x-ymir/ prefix.
    try link.report_with(
        &app,
        &client,
        .user_action,
        .project,
        .{ .method = .@"x-ymir/subagents/cleanup" },
        error.Remote,
    );
    try testing.expectEqualStrings(
        "Clean up subagent failed: limits unavailable",
        app.composer.notice(),
    );
    try testing.expect(std.mem.find(u8, app.composer.notice(), "x-ymir/") == null);

    app.intent = .create;
    try link.perform(&app, &client, arena, .{ .id = "p_1" });
    try testing.expectEqualStrings(
        "Create session failed: session s_1 is busy",
        app.composer.notice(),
    );

    // 3. User-action failure triggered while viewing a subagent tab attributes the subagent.
    try app.set_sessions(&.{.{ .id = "root", .title = "Root", .status = .idle }});
    try app.set_current("root");
    _ = app.load_subagents(&.{.{ .session = "yw_sub", .state = "running", .name = "Helper" }});
    app.open_subagent(0);
    app.pending_rename_id = try .from("yw_sub");
    @memcpy(app.pending_rename_title[0..5], "Title");
    app.pending_rename_len = 5;
    app.intent = .rename_session;
    try link.perform(&app, &client, arena, .{ .id = "p_1" });
    try testing.expectEqualStrings(
        "Subagent: Rename session failed: no such session",
        app.composer.notice(),
    );

    // 4. QueueSessionsFull preserves its user-facing capacity message as-is.
    try link.report_with(
        &app,
        &client,
        .user_action,
        .main,
        .{ .intent = .open },
        error.QueueSessionsFull,
    );
    try testing.expectEqualStrings(
        "All queue slots are in use. Open a queued session and recover or remove its rows.",
        app.composer.notice(),
    );

    // 5. Under debug policy, background RPC errors remain visible in the composer banner.
    app.composer.clear_notice();
    app.composer.notice_policy = .debug;
    app.limits_sync = .{};
    try link.sync_limits(&app, &client, arena);
    try testing.expectEqualStrings(
        "x-ymir/subagents/limits failed: limits unavailable",
        app.composer.notice(),
    );

    // 6. Lost links still propagate under release policy.
    app.composer.notice_policy = .release;
    try testing.expectError(
        error.Closed,
        link.report_with(
            &app,
            &client,
            .background,
            .project,
            .{ .method = .@"subagents/list" },
            error.Closed,
        ),
    );
}

test "link: switching subagent tabs or active session clears stale failure notices" {
    const prev_log = quiet_warnings();
    defer testing.log_level = prev_log;
    const gpa = testing.allocator;
    var app: App = .init(gpa);
    defer app.deinit();

    try app.set_sessions(&.{
        .{ .id = "s_1", .title = "First", .status = .idle },
        .{ .id = "s_2", .title = "Second", .status = .idle },
    });
    try app.set_current("s_1");
    _ = app.load_subagents(&.{.{ .session = "yw_1", .state = "done", .name = "Reviewer" }});

    // Failure notice on main clears when opening a subagent tab.
    app.composer.set_notice(.failure, "Compact context failed: busy", .{});
    app.open_subagent(0);
    try testing.expectEqualStrings("", app.composer.notice());

    // Failure notice on a subagent tab clears when switching back to main.
    app.composer.set_notice(.failure, "Subagent: Compact context failed: no such session", .{});
    app.activate_subagent_tab(null);
    try testing.expectEqualStrings("", app.composer.notice());

    // Failure notice on a subagent tab clears when closing that active tab.
    app.open_subagent(0);
    app.composer.set_notice(.failure, "Subagent: Resume subagent failed: closed", .{});
    app.close_subagent_tab(0);
    try testing.expectEqualStrings("", app.composer.notice());

    // Informational notices stay across tab switches.
    app.composer.set_notice(.info, "Subagent list is partial", .{});
    app.open_subagent(0);
    try testing.expectEqualStrings("Subagent list is partial", app.composer.notice());
    app.activate_subagent_tab(null);
    try testing.expectEqualStrings("Subagent list is partial", app.composer.notice());

    // Failure notice clears when switching active sessions and when leaving a session.
    app.composer.set_notice(.failure, "Rename session failed: forbidden", .{});
    try app.set_current("s_2");
    try testing.expectEqualStrings("", app.composer.notice());

    app.composer.set_notice(.failure, "Rename session failed: forbidden", .{});
    try app.leave_session();
    try testing.expectEqualStrings("", app.composer.notice());
}

/// A sidebar open and the frames that take its subscribe reply.
fn open_now(app: *App, client: *Client, arena: std.mem.Allocator, id: []const u8) !void {
    try link.open_sidebar(app, client, arena, id);
    try settle_open(app, client, arena);
}

/// The frames until the subscribe reply of a sidebar open shows the session.
pub fn settle_open(app: *App, client: *Client, arena: std.mem.Allocator) !void {
    return settle_open_in(app, client, arena, .{ .root = "/repo" });
}

/// `settle_open` for the frames of `project`.
pub fn settle_open_in(
    app: *App,
    client: *Client,
    arena: std.mem.Allocator,
    project: link.Project,
) !void {
    for (0..OPEN_FRAMES_MAX) |_| {
        if (app.opening == null) return;
        const handle = link.wait_handle(app, client) orelse return error.NotConnected;
        _ = try ymir_client.Wake.wait_ready(handle, TIMEOUT_MS);
        _ = try link.read_connected(app, client, arena, project);
    }
    return error.NotOpened;
}

/// One frame read after the reader task has a line: a reply written by the test may not be
/// in the client yet when the frame reads.
pub fn read_ready(
    app: *App,
    client: *Client,
    arena: std.mem.Allocator,
    project: link.Project,
) !bool {
    const handle = client.wait_handle() orelse return error.NotConnected;
    if (!try ymir_client.Wake.wait_ready(handle, TIMEOUT_MS)) return error.NoLine;
    return link.read_connected(app, client, arena, project);
}

/// `read_host` after the reader task has a line, when the link is up: a line written by the
/// test may not be in the client yet when the frame reads.
pub fn read_host_ready(
    app: *App,
    client: *Client,
    arena: std.mem.Allocator,
    project: link.Project,
) !bool {
    if (client.wait_handle()) |handle| _ = try ymir_client.Wake.wait_ready(handle, TIMEOUT_MS);
    return link.read_host(app, client, arena, project);
}

/// The frames until the model/list reply of an open is in.
fn settle_catalog(app: *App, client: *Client, arena: std.mem.Allocator) !void {
    const handle = client.wait_handle() orelse return error.NotConnected;
    for (0..OPEN_FRAMES_MAX) |_| {
        if (client.catalog_wait_ms() == 0) return;
        _ = try ymir_client.Wake.wait_ready(handle, TIMEOUT_MS);
        _ = try link.read_connected(app, client, arena, .{ .root = "/repo" });
    }
    return error.NoCatalog;
}

const OPEN_FRAMES_MAX = 64;

test "link: a sidebar open does not wait for the subscribe reply" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var host: FakeHost = try .init(testing.io);
    defer host.deinit(testing.io);
    var client: Client = try .init(gpa, testing.io, .{
        .name = "open-async-test",
        .timeout_ms = TIMEOUT_MS,
    });
    defer client.deinit();
    try client.connect(host.path());
    var peer = try host.server.accept(testing.io);
    defer peer.close(testing.io);
    client.served = .empty;
    client.served.insert(.@"session/subscribe");
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var app: App = .init(gpa);
    defer app.deinit();

    // The host has not answered: the open returns and the frame goes on.
    const timer = std.Io.Timestamp.now(testing.io, .awake);
    try link.open_sidebar(&app, &client, arena.allocator(), "s_1");
    const waited = timer.untilNow(testing.io, .awake);
    try testing.expect(waited.toMilliseconds() < TIMEOUT_MS);
    try testing.expectEqual(null, app.current());

    var writer = peer.writer(testing.io, &.{});
    try writer.interface.writeAll(
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"last_seq\":3,\"snapshot\":{" ++
            "\"snapshot_seq\":3,\"session\":{\"id\":\"s_1\",\"title\":\"Late\"," ++
            "\"status\":\"idle\",\"last_seq\":3}}}}\n",
    );
    for (0..OPEN_FRAMES_MAX) |_| {
        if (app.current() != null) break;
        const handle = link.wait_handle(&app, &client) orelse return error.NotConnected;
        _ = try ymir_client.Wake.wait_ready(handle, TIMEOUT_MS);
        _ = try link.read_connected(&app, &client, arena.allocator(), .{ .root = "/repo" });
    }
    try testing.expectEqualStrings("s_1", app.current() orelse "");
    try testing.expectEqual(3, client.delivered_seq("s_1").?);
}

test "link: the frame that takes a sidebar open's reply does not decode its snapshot" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var host: FakeHost = try .init(testing.io);
    defer host.deinit(testing.io);
    var client: Client = try .init(gpa, testing.io, .{
        .name = "open-decode-test",
        .timeout_ms = TIMEOUT_MS,
    });
    defer client.deinit();
    try client.connect(host.path());
    var peer = try host.server.accept(testing.io);
    defer peer.close(testing.io);
    client.served = .empty;
    client.served.insert(.@"session/subscribe");
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var app: App = .init(gpa);
    defer app.deinit();

    try link.open_sidebar(&app, &client, arena.allocator(), "s_1");
    var writer = peer.writer(testing.io, &.{});
    try writer.interface.writeAll(
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"last_seq\":3,\"snapshot\":{" ++
            "\"snapshot_seq\":3,\"session\":{\"id\":\"s_1\",\"title\":\"Late\"," ++
            "\"status\":\"idle\",\"last_seq\":3},\"items\":[" ++
            "{\"id\":\"i_1\",\"kind\":\"user_message\",\"status\":\"completed\"," ++
            "\"data\":{\"text\":\"Why?\"}}," ++
            "{\"id\":\"i_2\",\"kind\":\"agent_message\",\"status\":\"completed\"," ++
            "\"data\":{\"text\":\"Because.\"}}]}}}\n",
    );
    const handle = client.wait_handle() orelse return error.NotConnected;
    for (0..OPEN_FRAMES_MAX) |_| {
        if (client.peek_async_kind(.session_subscribe) != null) break;
        _ = try ymir_client.Wake.wait_ready(handle, TIMEOUT_MS);
        try client.poll_async_ready();
    } else return error.NoReply;

    // The frame with the reply goes on: the open still shows as in progress.
    _ = try link.read_connected(&app, &client, arena.allocator(), .{ .root = "/repo" });
    try testing.expectEqual(null, app.current());
    try testing.expectEqualStrings("s_1", if (app.opening) |*id| id.text() else "");

    try settle_open(&app, &client, arena.allocator());
    try testing.expectEqualStrings("s_1", app.current() orelse "");
    try testing.expectEqual(2, app.timeline.rows.len);
    try testing.expectEqualStrings("Because.", app.timeline.row(1).body);
    try testing.expectEqual(3, client.delivered_seq("s_1").?);
}

test "link: 1-shot subscribe snapshot applies model, settings, and stats without session/read" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var host: FakeHost = try .init(testing.io);
    defer host.deinit(testing.io);
    var client: Client = try .init(gpa, testing.io, .{
        .name = "snapshot-1shot-test",
        .timeout_ms = TIMEOUT_MS,
    });
    defer client.deinit();
    try client.connect(host.path());
    var peer = try host.server.accept(testing.io);
    defer peer.close(testing.io);
    client.served = .empty;
    inline for (.{
        .@"session/subscribe", .@"session/read",   .@"settings/read",
        .@"model/list",        .@"subagents/list",
    }) |method| client.served.insert(method);

    // Single subscribe reply carries settings (model, mode, thinking) + stats (with tree_cost).
    var writer = peer.writer(testing.io, &.{});
    try writer.interface.writeAll(
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"last_seq\":3,\"snapshot\":{" ++
            "\"snapshot_seq\":3,\"session\":{\"id\":\"s_1\",\"title\":\"Fast open\"," ++
            "\"status\":\"idle\",\"last_seq\":3}," ++
            "\"settings\":[" ++
            "{\"key\":\"model\",\"value\":\"anthropic/claude-opus-4-7\",\"scope\":\"session\"}," ++
            "{\"key\":\"mode\",\"value\":\"auto\",\"scope\":\"session\"}," ++
            "{\"key\":\"thinking\",\"value\":\"high\",\"scope\":\"session\"}]," ++
            "\"stats\":{\"tokens\":155,\"input\":100,\"output\":40," ++
            "\"cache_read\":10,\"cache_write\":5,\"cost\":0.30,\"context_window\":200000," ++
            "\"cost_accounting\":{\"reported\":0.30,\"estimated\":0,\"known\":1," ++
            "\"estimates\":0,\"unknown\":0,\"input_usd\":0,\"output_usd\":0," ++
            "\"cache_read_usd\":0,\"cache_write_usd\":0}," ++
            "\"tree_cost\":{\"main\":0.30,\"subagents\":0.45,\"total\":0.75,\"unknown\":0}}}}}\n",
    );

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var app: App = .init(gpa);
    defer app.deinit();

    // The frame of the subscribe reply applies settings and stats.
    try open_now(&app, &client, arena.allocator(), "s_1");
    try writer.interface.writeAll(
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"models\":[]}}\n" ++
            "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"subagents\":[]}}\n",
    );
    try testing.expectEqualStrings("anthropic/claude-opus-4-7", app.status.model());
    try testing.expectEqual(
        @as(?u8, 2),
        app.status.current[@import("../layouts/status/status.zig").MODE_SETTING],
    );
    try testing.expectEqual(@as(i64, 100), app.status.input);
    try testing.expectEqual(@as(i64, 40), app.status.output);
    try testing.expectEqual(@as(i64, 200_000), app.status.context_window);
    try testing.expectApproxEqAbs(@as(f64, 0.30), app.status.cost.?, 1e-6);

    // Next frame finishes open with catalog and subagents/list only.
    for (0..50) |_| {
        _ = try link.read_connected(&app, &client, arena.allocator(), .{ .root = "/repo" });
        if (client.catalog_wait_ms() == 0) break;
        try testing.io.sleep(.fromMilliseconds(2), .awake);
    }
    try link.perform(&app, &client, arena.allocator(), .{ .root = "/repo" });
    try testing.expect(app.open_details == null);

    client.close_link();
    var rbuf: [2048]u8 = undefined;
    var reader = peer.reader(testing.io, &rbuf);
    const l1 = (try reader.interface.takeDelimiter('\n')) orelse return error.TestUnexpectedResult;
    const l2 = (try reader.interface.takeDelimiter('\n')) orelse return error.TestUnexpectedResult;
    const l3 = (try reader.interface.takeDelimiter('\n')) orelse return error.TestUnexpectedResult;
    try testing.expect(std.mem.find(u8, l1, "\"session/subscribe\"") != null);
    try testing.expect(std.mem.find(u8, l2, "\"model/list\"") != null);
    try testing.expect(std.mem.find(u8, l3, "\"subagents/list\"") != null);
    try testing.expectEqual(@as(?[]u8, null), try reader.interface.takeDelimiter('\n'));
}

test "link: poll_subagent_diffs dispatches non-blockingly and completes in read_connected" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var host: FakeHost = try .init(testing.io);
    defer host.deinit(testing.io);
    var client: Client = try .init(gpa, testing.io, .{
        .name = "async-subagent-diff",
        .timeout_ms = TIMEOUT_MS,
    });
    defer client.deinit();
    try client.connect(host.path());
    var peer = try host.server.accept(testing.io);
    defer peer.close(testing.io);

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_current("root");
    app.wall_ms = 1_800_000_000_000;
    try app.subagents.update(.{ .session = "w_async", .state = "running" });

    // Peer has not written a reply yet: poll_subagent_diffs returns without blocking.
    try link.poll_subagent_diffs(&app, &client, arena.allocator());
    try testing.expect(client.has_async(.subagent_diff));
    try testing.expect(app.subagent_diff.shown("w_async", false) == null);

    // Verify request was sent with stats_only = true.
    var rbuf: [512]u8 = undefined;
    var reader = peer.reader(testing.io, &rbuf);
    const req_line = try reader.interface.takeDelimiterExclusive('\n');
    try testing.expect(std.mem.find(u8, req_line, "\"vcs/diff\"") != null);
    try testing.expect(std.mem.find(u8, req_line, "\"stats_only\":true") != null);

    // Calling poll_subagent_diffs again while in flight does not send a duplicate request.
    try link.poll_subagent_diffs(&app, &client, arena.allocator());
    try testing.expect(client.has_async(.subagent_diff));

    // Now the peer replies; read_connected drains the completed async reply and updates counts.
    var writer = peer.writer(testing.io, &.{});
    try writer.interface.writeAll(
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"diff\":\"\",\"files\":[" ++
            "{\"path\":\"x.zig\",\"status\":\"modified\",\"added\":12,\"deleted\":4}]}}\n",
    );
    var updated = false;
    for (0..50) |_| {
        if (try link.read_connected(&app, &client, arena.allocator(), .{ .root = "/repo" })) {
            updated = true;
            break;
        }
        try testing.io.sleep(.fromMilliseconds(2), .awake);
    }
    try testing.expect(updated);
    try testing.expect(!client.has_async(.subagent_diff));
    const shown = app.subagent_diff.shown("w_async", false) orelse return error.TestExpectedCounts;
    try testing.expectEqual(@as(u32, 12), shown.added);
    try testing.expectEqual(@as(u32, 4), shown.deleted);
}

test "link: finish_open dispatches secondary hydration asynchronously and completes out-of-order" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var host: FakeHost = try .init(testing.io);
    defer host.deinit(testing.io);
    var client: Client = try .init(gpa, testing.io, .{
        .name = "async-finish-open",
        .timeout_ms = TIMEOUT_MS,
    });
    defer client.deinit();
    try client.connect(host.path());
    var peer = try host.server.accept(testing.io);
    defer peer.close(testing.io);
    client.served = .empty;
    inline for (.{
        .@"session/subscribe", .@"session/read",   .@"settings/read",
        .@"model/list",        .@"subagents/list",
    }) |method| client.served.insert(method);

    // Older-style snapshot without settings/stats: finish_open must dispatch session/read,
    // settings/read, and subagents/list asynchronously without blocking for their replies.
    var writer = peer.writer(testing.io, &.{});
    try writer.interface.writeAll(
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"last_seq\":1,\"snapshot\":{" ++
            "\"snapshot_seq\":1,\"session\":{\"id\":\"s_old\"," ++
            "\"status\":\"idle\",\"last_seq\":1}}}}\n",
    );

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var app: App = .init(gpa);
    defer app.deinit();

    try open_now(&app, &client, arena.allocator(), "s_old");
    try writer.interface.writeAll("{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"models\":[]}}\n");
    for (0..50) |_| {
        _ = try link.read_connected(&app, &client, arena.allocator(), .{ .root = "/repo" });
        if (client.catalog_wait_ms() == 0) break;
        try testing.io.sleep(.fromMilliseconds(2), .awake);
    }

    // finish_open returns immediately without waiting for ids 3, 4, 5!
    try link.perform(&app, &client, arena.allocator(), .{ .root = "/repo" });
    try testing.expect(app.open_details == null);
    try testing.expect(client.has_async(.session_read));
    try testing.expect(client.has_async(.settings_read));
    try testing.expect(client.has_async(.subagents_list));

    // Now peer replies OUT OF ORDER: subagents/list (5), settings/read (4), session/read (3).
    try writer.interface.writeAll(
        "{\"jsonrpc\":\"2.0\",\"id\":5,\"result\":{\"subagents\":[" ++
            "{\"session\":\"w_9\",\"state\":\"done\"}]}}\n" ++
            "{\"jsonrpc\":\"2.0\",\"id\":4,\"result\":{\"settings\":[" ++
            "{\"key\":\"mode\",\"value\":\"full\",\"scope\":\"session\"}]}}\n" ++
            "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"session\":{" ++
            "\"id\":\"s_old\",\"status\":\"idle\",\"last_seq\":1}," ++
            "\"settings\":[{\"key\":\"model\",\"value\":\"openai-chatgpt/gpt-5\"," ++
            "\"scope\":\"session\"}],\"stats\":{\"tokens\":99,\"input\":70," ++
            "\"output\":29,\"cost\":0.05,\"context_window\":128000}}}\n",
    );

    for (0..50) |_| {
        _ = try link.read_connected(&app, &client, arena.allocator(), .{ .root = "/repo" });
        if (!client.has_async(.session_read) and
            !client.has_async(.settings_read) and
            !client.has_async(.subagents_list)) break;
        try testing.io.sleep(.fromMilliseconds(2), .awake);
    }
    try testing.expect(!client.has_async(.session_read));
    try testing.expect(!client.has_async(.settings_read));
    try testing.expect(!client.has_async(.subagents_list));
    try testing.expectEqualStrings("openai-chatgpt/gpt-5", app.status.model());
    try testing.expectEqual(
        @as(?u8, 3),
        app.status.current[@import("../layouts/status/status.zig").MODE_SETTING],
    );
    try testing.expectEqual(@as(i64, 70), app.status.input);
    try testing.expectEqual(@as(i64, 29), app.status.output);
    try testing.expectEqual(@as(i64, 128_000), app.status.context_window);
    try testing.expect(app.subagents.find("w_9") != null);
}

test "link: switching sessions preserves live subagents and seeds on return" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var host: FakeHost = try .init(testing.io);
    defer host.deinit(testing.io);
    var client: Client = try .init(gpa, testing.io, .{
        .name = "subagent-switch",
        .timeout_ms = TIMEOUT_MS,
    });
    defer client.deinit();
    try client.connect(host.path());
    var peer = try host.server.accept(testing.io);
    defer peer.close(testing.io);
    client.served = .empty;
    inline for (.{
        .@"session/subscribe", .@"session/unsubscribe",
        .@"model/list",        .@"subagents/list",
    }) |method| client.served.insert(method);

    var writer = peer.writer(testing.io, &.{});
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_sessions(&.{
        .{ .id = "s_a", .title = "Session A", .status = .idle },
        .{ .id = "s_b", .title = "Session B", .status = .idle },
    });

    // Open s_a via sidebar (details == .background) with empty snapshot.subagents.
    try writer.interface.writeAll(
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"last_seq\":1,\"snapshot\":{" ++
            "\"snapshot_seq\":1,\"session\":{\"id\":\"s_a\"," ++
            "\"status\":\"idle\",\"last_seq\":1}}}}\n",
    );
    try open_now(&app, &client, arena.allocator(), "s_a");
    try writer.interface.writeAll("{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"models\":[]}}\n");
    try app.update_subagent(.{
        .session = "sub_a1",
        .state = "running",
        .role = "subagent",
        .name = "Alpha run",
    });
    try testing.expectEqual(@as(u32, 1), app.listed_subagent_count(0));

    // Switch to s_b: s_a's live subagent is flushed into app.side.background and stays visible.
    try writer.interface.writeAll(
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"last_seq\":1,\"snapshot\":{" ++
            "\"snapshot_seq\":1,\"session\":{\"id\":\"s_b\"," ++
            "\"status\":\"idle\",\"last_seq\":1}}}}\n",
    );
    try open_now(&app, &client, arena.allocator(), "s_b");
    try writer.interface.writeAll("{\"jsonrpc\":\"2.0\",\"id\":4,\"result\":{\"models\":[]}}\n");
    try testing.expectEqual(@as(u32, 1), app.listed_subagent_count(0));
    try testing.expect(app.side.background.has_live("s_a"));

    // A live subagent.updated event for background session s_a updates its sidebar roster.
    const bg_ev = try link.apply(&app, arena.allocator(), .{
        .event = .{
            .session = "s_a",
            .seq = 2,
            .type = .@"subagent.updated",
            .data = .{ .object = try subagent_event_object(
                arena.allocator(),
                "sub_a2",
                "sleeping",
                "Beta run",
            ) },
        },
    });
    try testing.expectEqual(ymir_client.timeline.Change.applied, bg_ev);
    try testing.expectEqual(@as(u32, 2), app.listed_subagent_count(0));

    // Switch back to s_a with empty snapshot.subagents: cached live subagents show immediately
    // before async subagents/list arrives, and finish_open still dispatches subagents/list.
    try writer.interface.writeAll(
        "{\"jsonrpc\":\"2.0\",\"id\":5,\"result\":{\"last_seq\":2,\"snapshot\":{" ++
            "\"snapshot_seq\":2,\"session\":{\"id\":\"s_a\"," ++
            "\"status\":\"idle\",\"last_seq\":2}}}}\n",
    );
    try open_now(&app, &client, arena.allocator(), "s_a");
    try writer.interface.writeAll("{\"jsonrpc\":\"2.0\",\"id\":6,\"result\":{\"models\":[]}}\n");
    try testing.expectEqual(@as(u32, 2), app.subagent_count());
    try testing.expect(app.subagents.find("sub_a1") != null);
    try testing.expect(app.subagents.find("sub_a2") != null);
    try testing.expect(app.subagents_refresh_due);

    for (0..50) |_| {
        _ = try link.read_connected(&app, &client, arena.allocator(), .{ .root = "/repo" });
        if (client.catalog_wait_ms() == 0) break;
        try testing.io.sleep(.fromMilliseconds(2), .awake);
    }
    try link.perform(&app, &client, arena.allocator(), .{ .root = "/repo" });
    try testing.expect(client.has_async_tag(.subagents_list, "s_a"));

    // Async subagents/list completes and updates cleanly.
    const list_id = find_async_id(&client, .subagents_list, "s_a").?;
    const reply = try std.fmt.allocPrint(
        arena.allocator(),
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"subagents\":[" ++
            "{{\"session\":\"sub_a1\",\"state\":\"done\",\"name\":\"Alpha run\"}}," ++
            "{{\"session\":\"sub_a2\",\"state\":\"running\",\"name\":\"Beta run\"}}]}}}}\n",
        .{list_id},
    );
    try writer.interface.writeAll(reply);
    for (0..50) |_| {
        _ = try link.read_connected(&app, &client, arena.allocator(), .{ .root = "/repo" });
        if (!client.has_async_tag(.subagents_list, "s_a")) break;
        try testing.io.sleep(.fromMilliseconds(2), .awake);
    }
    const a1 = app.subagents.find("sub_a1").?;
    const a2 = app.subagents.find("sub_a2").?;
    try testing.expectEqual(subagent_tabs.State.done, app.subagents.states[@backingInt(a1)]);
    try testing.expectEqual(subagent_tabs.State.running, app.subagents.states[@backingInt(a2)]);
}

test "link: parked session applies subagent.updated and stays subscribed past RELEASE_KEEP" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var host: FakeHost = try .init(testing.io);
    defer host.deinit(testing.io);
    var client: Client = try .init(gpa, testing.io, .{
        .name = "subagent-parked",
        .timeout_ms = TIMEOUT_MS,
    });
    defer client.deinit();
    try client.connect(host.path());
    var peer = try host.server.accept(testing.io);
    defer peer.close(testing.io);
    client.served = .empty;
    inline for (.{
        .@"session/subscribe", .@"session/unsubscribe",
    }) |method| client.served.insert(method);

    var writer = peer.writer(testing.io, &.{});
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var app: App = .init(gpa);
    defer app.deinit();

    const keep = @import("../state/session_views.zig").RELEASE_KEEP;
    var next_id: u64 = 1;
    // Open s_0 with a live subagent (no watched queue yet): has_live must retain subscription.
    try writer.interface.writeAll(try std.fmt.allocPrint(
        arena.allocator(),
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"last_seq\":1,\"snapshot\":{{" ++
            "\"snapshot_seq\":1,\"session\":{{\"id\":\"s_0\"," ++
            "\"status\":\"idle\",\"last_seq\":1}}}}}}}}\n",
        .{next_id},
    ));
    next_id += 1;
    try open_now(&app, &client, arena.allocator(), "s_0");
    try app.update_subagent(.{
        .session = "sub_keep",
        .state = "running",
        .role = "subagent",
        .name = "Long run",
    });

    // Switch across keep + 1 other sessions: s_0 moves past RELEASE_KEEP at i == keep without
    // unsubscribing, while s_1 (no live subagents) unsubscribes at i == keep + 1.
    for (1..keep + 2) |i| {
        const sid = try std.fmt.allocPrint(arena.allocator(), "s_{d}", .{i});
        try writer.interface.writeAll(try std.fmt.allocPrint(
            arena.allocator(),
            "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"last_seq\":1,\"snapshot\":{{" ++
                "\"snapshot_seq\":1,\"session\":{{\"id\":\"{s}\"," ++
                "\"status\":\"idle\",\"last_seq\":1}}}}}}}}\n",
            .{ next_id, sid },
        ));
        next_id += 1;
        if (i == keep + 1) {
            try writer.interface.writeAll(try std.fmt.allocPrint(
                arena.allocator(),
                "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{}}}}\n",
                .{next_id},
            ));
            next_id += 1;
        }
        try open_now(&app, &client, arena.allocator(), sid);
    }
    try testing.expect(client.delivered_seq("s_0") != null);
    try testing.expect(client.delivered_seq("s_1") == null);
    try testing.expect(app.side.background.has_live("s_0"));

    // Mark s_0's queue as watching so events route through apply_parked.
    _ = try app.queues.get(gpa, "s_0");
    if (app.queues.slot_for("s_0")) |slot| {
        slot.watching = true;
        slot.last_seq = 1;
    }

    // Parked session s_0 receives subagent.updated and updates its background row.
    const parked_ev = try link.apply(&app, arena.allocator(), .{
        .event = .{
            .session = "s_0",
            .seq = 2,
            .type = .@"subagent.updated",
            .data = .{ .object = try subagent_event_object(
                arena.allocator(),
                "sub_keep",
                "sleeping",
                "Long run",
            ) },
        },
    });
    try testing.expectEqual(ymir_client.timeline.Change.applied, parked_ev);
    try testing.expectEqual(
        subagent_tabs.State.sleeping,
        app.side.background.find_state("s_0", "sub_keep").?,
    );
}

test "link: partial fetch_rosters preserves cached live subagents across project switches" {
    const gpa = testing.allocator;
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_sessions(&.{
        .{ .id = "s_1", .title = "One", .status = .idle },
        .{ .id = "s_2", .title = "Two", .status = .idle },
    });
    try app.side.background.append("s_1", &.{.{
        .session = "sub_1",
        .state = "running",
        .name = "Active one",
    }}, &.{});
    try app.side.background.append("s_2", &.{.{
        .session = "sub_2",
        .state = "sleeping",
        .name = "Sleeping two",
    }}, &.{});

    // Install a partial page where s_1 was received with updated rows, but s_2 failed (!received).
    var page: link.SessionPage = .{
        .sessions = &.{
            .{ .id = "s_1", .title = "One", .status = .idle },
            .{ .id = "s_2", .title = "Two", .status = .idle },
        },
        .partial = true,
    };
    page.rosters[0] = &.{.{
        .session = "sub_1",
        .state = "running",
        .name = "Active one",
    }};
    page.received[0] = true;
    page.received[1] = false;

    try link.install_sessions(&app, &page);
    try testing.expectEqual(
        subagent_tabs.State.running,
        app.side.background.find_state("s_1", "sub_1").?,
    );
    try testing.expectEqual(
        subagent_tabs.State.sleeping,
        app.side.background.find_state("s_2", "sub_2").?,
    );
}

test "link: async subagents/list updates background roster and stale empty keeps live" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var host: FakeHost = try .init(testing.io);
    defer host.deinit(testing.io);
    var client: Client = try .init(gpa, testing.io, .{
        .name = "subagent-async-away",
        .timeout_ms = TIMEOUT_MS,
    });
    defer client.deinit();
    try client.connect(host.path());
    var peer = try host.server.accept(testing.io);
    defer peer.close(testing.io);
    client.served = .empty;
    inline for (.{
        .@"session/subscribe", .@"session/unsubscribe",
        .@"model/list",        .@"subagents/list",
    }) |method| client.served.insert(method);

    var writer = peer.writer(testing.io, &.{});
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_sessions(&.{
        .{ .id = "s_a", .title = "A", .status = .idle },
        .{ .id = "s_b", .title = "B", .status = .idle },
    });

    // Open s_a and let finish_open start async subagents/list for s_a.
    try writer.interface.writeAll(
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"last_seq\":1,\"snapshot\":{" ++
            "\"snapshot_seq\":1,\"session\":{\"id\":\"s_a\"," ++
            "\"status\":\"idle\",\"last_seq\":1}}}}\n",
    );
    try open_now(&app, &client, arena.allocator(), "s_a");
    try writer.interface.writeAll("{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"models\":[]}}\n");
    for (0..50) |_| {
        _ = try link.read_connected(&app, &client, arena.allocator(), .{ .root = "/repo" });
        if (client.catalog_wait_ms() == 0) break;
        try testing.io.sleep(.fromMilliseconds(2), .awake);
    }
    try link.perform(&app, &client, arena.allocator(), .{ .root = "/repo" });
    const list_a_id = find_async_id(&client, .subagents_list, "s_a").?;

    // Switch to s_b while s_a's subagents/list is still in flight.
    try writer.interface.writeAll(
        "{\"jsonrpc\":\"2.0\",\"id\":4,\"result\":{\"last_seq\":1,\"snapshot\":{" ++
            "\"snapshot_seq\":1,\"session\":{\"id\":\"s_b\"," ++
            "\"status\":\"idle\",\"last_seq\":1}}}}\n",
    );
    try open_now(&app, &client, arena.allocator(), "s_b");
    try writer.interface.writeAll("{\"jsonrpc\":\"2.0\",\"id\":5,\"result\":{\"models\":[]}}\n");

    // s_a's async subagents/list reply arrives after switching away -> updates background roster.
    try writer.interface.writeAll(try std.fmt.allocPrint(
        arena.allocator(),
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"subagents\":[" ++
            "{{\"session\":\"sub_late\",\"state\":\"running\",\"name\":\"Late arrival\"}}]}}}}\n",
        .{list_a_id},
    ));
    for (0..50) |_| {
        _ = try link.read_connected(&app, &client, arena.allocator(), .{ .root = "/repo" });
        if (!client.has_async_tag(.subagents_list, "s_a")) break;
        try testing.io.sleep(.fromMilliseconds(2), .awake);
    }
    try testing.expectEqual(
        subagent_tabs.State.running,
        app.side.background.find_state("s_a", "sub_late").?,
    );

    // Now finish_open on s_b starts subagents/list for s_b; a live subagent.updated arrives
    // while in flight, then a stale empty subagents/list arrives -> live subagent must survive.
    for (0..50) |_| {
        _ = try link.read_connected(&app, &client, arena.allocator(), .{ .root = "/repo" });
        if (client.catalog_wait_ms() == 0) break;
        try testing.io.sleep(.fromMilliseconds(2), .awake);
    }
    try link.perform(&app, &client, arena.allocator(), .{ .root = "/repo" });
    const list_b_id = find_async_id(&client, .subagents_list, "s_b").?;
    try app.update_subagent(.{
        .session = "sub_b_live",
        .state = "running",
        .name = "Fresh run",
    });
    try writer.interface.writeAll(try std.fmt.allocPrint(
        arena.allocator(),
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"subagents\":[]}}}}\n",
        .{list_b_id},
    ));
    for (0..50) |_| {
        _ = try link.read_connected(&app, &client, arena.allocator(), .{ .root = "/repo" });
        if (!client.has_async_tag(.subagents_list, "s_b")) break;
        try testing.io.sleep(.fromMilliseconds(2), .awake);
    }
    try testing.expect(app.subagents.find("sub_b_live") != null);
}

fn subagent_event_object(
    allocator: std.mem.Allocator,
    session: []const u8,
    state: []const u8,
    name: []const u8,
) !std.json.ObjectMap {
    var obj: std.json.ObjectMap = .empty;
    try obj.put(allocator, "session", .{ .string = session });
    try obj.put(allocator, "state", .{ .string = state });
    try obj.put(allocator, "name", .{ .string = name });
    return obj;
}

test "link: concurrent subagents/list requests keep per-request epoch across session switches" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var host: FakeHost = try .init(testing.io);
    defer host.deinit(testing.io);
    var client: Client = try .init(gpa, testing.io, .{
        .name = "subagent-concurrent-list",
        .timeout_ms = TIMEOUT_MS,
    });
    defer client.deinit();
    try client.connect(host.path());
    var peer = try host.server.accept(testing.io);
    defer peer.close(testing.io);
    client.served = .empty;
    inline for (.{
        .@"session/subscribe", .@"session/unsubscribe",
        .@"model/list",        .@"subagents/list",
    }) |method| client.served.insert(method);

    var writer = peer.writer(testing.io, &.{});
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_sessions(&.{
        .{ .id = "s_a", .title = "A", .status = .idle },
        .{ .id = "s_b", .title = "B", .status = .idle },
    });

    // Open s_a and launch s_a's async subagents/list at epoch 0.
    try writer.interface.writeAll(
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"last_seq\":1,\"snapshot\":{" ++
            "\"snapshot_seq\":1,\"session\":{\"id\":\"s_a\"," ++
            "\"status\":\"idle\",\"last_seq\":1}}}}\n",
    );
    try open_now(&app, &client, arena.allocator(), "s_a");
    try writer.interface.writeAll("{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"models\":[]}}\n");
    for (0..50) |_| {
        _ = try link.read_connected(&app, &client, arena.allocator(), .{ .root = "/repo" });
        if (client.catalog_wait_ms() == 0) break;
        try testing.io.sleep(.fromMilliseconds(2), .awake);
    }
    try link.perform(&app, &client, arena.allocator(), .{ .root = "/repo" });
    const list_a_id = find_async_id(&client, .subagents_list, "s_a").?;

    // A live subagent.updated lands for s_a (epoch becomes 1) before switching to s_b.
    try app.update_subagent(.{
        .session = "sub_a_live",
        .state = "running",
        .role = "subagent",
        .name = "Keep me",
    });

    // Switch to s_b and launch s_b's async subagents/list at epoch 1 while s_a's is still in
    // flight. s_a's per-request epoch (0) must not be clobbered by s_b's launch.
    try writer.interface.writeAll(
        "{\"jsonrpc\":\"2.0\",\"id\":4,\"result\":{\"last_seq\":1,\"snapshot\":{" ++
            "\"snapshot_seq\":1,\"session\":{\"id\":\"s_b\"," ++
            "\"status\":\"idle\",\"last_seq\":1}}}}\n",
    );
    try open_now(&app, &client, arena.allocator(), "s_b");
    try writer.interface.writeAll("{\"jsonrpc\":\"2.0\",\"id\":5,\"result\":{\"models\":[]}}\n");
    for (0..50) |_| {
        _ = try link.read_connected(&app, &client, arena.allocator(), .{ .root = "/repo" });
        if (client.catalog_wait_ms() == 0) break;
        try testing.io.sleep(.fromMilliseconds(2), .awake);
    }
    try link.perform(&app, &client, arena.allocator(), .{ .root = "/repo" });
    const list_b_id = find_async_id(&client, .subagents_list, "s_b").?;

    // s_a's stale empty reply arrives -> must not wipe s_a's live subagent from background.
    try writer.interface.writeAll(try std.fmt.allocPrint(
        arena.allocator(),
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"subagents\":[]}}}}\n",
        .{list_a_id},
    ));
    for (0..50) |_| {
        _ = try link.read_connected(&app, &client, arena.allocator(), .{ .root = "/repo" });
        if (!client.has_async_tag(.subagents_list, "s_a")) break;
        try testing.io.sleep(.fromMilliseconds(2), .awake);
    }
    try testing.expectEqual(
        subagent_tabs.State.running,
        app.side.background.find_state("s_a", "sub_a_live").?,
    );

    // s_b's fresh reply arrives (epoch 1 == 1) -> loads normally for s_b.
    try writer.interface.writeAll(try std.fmt.allocPrint(
        arena.allocator(),
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"subagents\":[" ++
            "{{\"session\":\"sub_b_1\",\"state\":\"running\",\"name\":\"B run\"}}]}}}}\n",
        .{list_b_id},
    ));
    for (0..50) |_| {
        _ = try link.read_connected(&app, &client, arena.allocator(), .{ .root = "/repo" });
        if (!client.has_async_tag(.subagents_list, "s_b")) break;
        try testing.io.sleep(.fromMilliseconds(2), .awake);
    }
    try testing.expect(app.subagents.find("sub_b_1") != null);
}

test "link: stale subagents/list does not resurrect terminal or dismissed subagents" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var host: FakeHost = try .init(testing.io);
    defer host.deinit(testing.io);
    var client: Client = try .init(gpa, testing.io, .{
        .name = "subagent-stale-merge",
        .timeout_ms = TIMEOUT_MS,
    });
    defer client.deinit();
    try client.connect(host.path());
    var peer = try host.server.accept(testing.io);
    defer peer.close(testing.io);
    client.served = .empty;
    inline for (.{
        .@"session/subscribe", .@"session/unsubscribe",
        .@"model/list",        .@"subagents/list",
    }) |method| client.served.insert(method);

    var writer = peer.writer(testing.io, &.{});
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_sessions(&.{
        .{ .id = "s_a", .title = "A", .status = .idle },
        .{ .id = "s_b", .title = "B", .status = .idle },
    });

    // Open s_a and launch async subagents/list.
    try writer.interface.writeAll(
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"last_seq\":1,\"snapshot\":{" ++
            "\"snapshot_seq\":1,\"session\":{\"id\":\"s_a\"," ++
            "\"status\":\"idle\",\"last_seq\":1}}}}\n",
    );
    try open_now(&app, &client, arena.allocator(), "s_a");
    try writer.interface.writeAll("{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"models\":[]}}\n");
    for (0..50) |_| {
        _ = try link.read_connected(&app, &client, arena.allocator(), .{ .root = "/repo" });
        if (client.catalog_wait_ms() == 0) break;
        try testing.io.sleep(.fromMilliseconds(2), .awake);
    }
    try link.perform(&app, &client, arena.allocator(), .{ .root = "/repo" });
    const list_a_id = find_async_id(&client, .subagents_list, "s_a").?;

    // Live updates finish sub_term and dismiss sub_dismissed before the list reply arrives.
    try app.update_subagent(.{
        .session = "sub_term",
        .state = "done",
        .role = "subagent",
        .name = "Finished",
    });
    const view_idx = app.view_index("s_a").?;
    try app.views.items[view_idx].dismissed.reserve(gpa, 1);
    app.views.items[view_idx].dismissed.hide("sub_dismissed", .done);
    const epoch_before = app.subagent_event_epoch;

    // Stale reply contains stale running state for sub_term, ended state for sub_dismissed,
    // and a genuinely unseen running sub_other.
    try writer.interface.writeAll(try std.fmt.allocPrint(
        arena.allocator(),
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"subagents\":[" ++
            "{{\"session\":\"sub_term\",\"state\":\"running\",\"name\":\"Stale\"}}," ++
            "{{\"session\":\"sub_dismissed\",\"state\":\"done\",\"name\":\"Hidden\"}}," ++
            "{{\"session\":\"sub_other\",\"state\":\"running\",\"name\":\"Other\"}}]}}}}\n",
        .{list_a_id},
    ));
    for (0..50) |_| {
        _ = try link.read_connected(&app, &client, arena.allocator(), .{ .root = "/repo" });
        if (!client.has_async_tag(.subagents_list, "s_a")) break;
        try testing.io.sleep(.fromMilliseconds(2), .awake);
    }

    // Stale merge must not advance subagent_event_epoch, resurrect sub_term, or show dismissed.
    try testing.expectEqual(epoch_before, app.subagent_event_epoch);
    const term_slot = app.subagents.find("sub_term").?;
    try testing.expectEqual(
        subagent_tabs.State.done,
        app.subagents.states[@backingInt(term_slot)],
    );
    try testing.expect(app.subagents.find("sub_dismissed") == null);
    try testing.expect(app.subagents.find("sub_other") != null);

    // Background stale merge also preserves terminal state, dismissed rows, and epoch.
    try app.merge_stale_background_subagent("s_a", .{
        .session = "sub_bg_term",
        .state = "done",
        .name = "BG done",
    });
    try app.merge_stale_background_subagent("s_a", .{
        .session = "sub_bg_term",
        .state = "running",
        .name = "BG stale",
    });
    try app.merge_stale_background_subagent("s_a", .{
        .session = "sub_dismissed",
        .state = "done",
        .name = "BG hidden",
    });
    try testing.expectEqual(epoch_before, app.subagent_event_epoch);
    try testing.expectEqual(
        subagent_tabs.State.done,
        app.side.background.find_state("s_a", "sub_bg_term").?,
    );
    try testing.expect(app.side.background.find_state("s_a", "sub_dismissed") == null);
}

test "link: queue_link.advance_parked keeps subscription while parked session has live subagent" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var host: FakeHost = try .init(testing.io);
    defer host.deinit(testing.io);
    var client: Client = try .init(gpa, testing.io, .{
        .name = "subagent-parked-queue",
        .timeout_ms = TIMEOUT_MS,
    });
    defer client.deinit();
    try client.connect(host.path());
    var peer = try host.server.accept(testing.io);
    defer peer.close(testing.io);
    client.served = .empty;
    inline for (.{
        .@"session/subscribe", .@"session/unsubscribe",
    }) |method| client.served.insert(method);

    var writer = peer.writer(testing.io, &.{});
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var app: App = .init(gpa);
    defer app.deinit();

    // Open s_0 with a live subagent, then switch to s_1 so s_0 is parked.
    try writer.interface.writeAll(
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"last_seq\":1,\"snapshot\":{" ++
            "\"snapshot_seq\":1,\"session\":{\"id\":\"s_0\"," ++
            "\"status\":\"idle\",\"last_seq\":1}}}}\n",
    );
    try open_now(&app, &client, arena.allocator(), "s_0");
    try app.update_subagent(.{
        .session = "sub_live",
        .state = "running",
        .role = "subagent",
        .name = "Active",
    });

    try writer.interface.writeAll(
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"last_seq\":1,\"snapshot\":{" ++
            "\"snapshot_seq\":1,\"session\":{\"id\":\"s_1\"," ++
            "\"status\":\"idle\",\"last_seq\":1}}}}\n",
    );
    try open_now(&app, &client, arena.allocator(), "s_1");
    try testing.expect(app.side.background.has_live("s_0"));
    try testing.expect(client.delivered_seq("s_0") != null);

    // Mark s_0 as a parked watched queue that has just drained to empty.
    _ = try app.queues.get(gpa, "s_0");
    const slot = app.queues.slot_for("s_0").?;
    slot.watching = true;
    slot.queue.needs_snapshot = false;

    // Draining the parked queue must NOT unsubscribe s_0 while sub_live is active.
    try queue_link.advance_parked(&app, &client, arena.allocator());
    try testing.expect(!slot.watching);
    try testing.expect(client.delivered_seq("s_0") != null);

    // Once sub_live finishes, draining a watched parked queue unsubscribes normally.
    try app.update_background_subagent("s_0", .{
        .session = "sub_live",
        .state = "done",
        .role = "subagent",
        .name = "Active",
    });
    try testing.expect(!app.side.background.has_live("s_0"));
    slot.watching = true;
    try writer.interface.writeAll("{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{}}\n");
    try queue_link.advance_parked(&app, &client, arena.allocator());
    try testing.expect(!slot.watching);
    try testing.expect(client.delivered_seq("s_0") == null);
}

test "link: /btw tab keeps live subagents across switches and routes events symmetrically" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var host: FakeHost = try .init(testing.io);
    defer host.deinit(testing.io);
    var client: Client = try .init(gpa, testing.io, .{
        .name = "subagent-btw-switch",
        .timeout_ms = TIMEOUT_MS,
    });
    defer client.deinit();
    try client.connect(host.path());
    var peer = try host.server.accept(testing.io);
    defer peer.close(testing.io);
    client.served = .empty;
    inline for (.{
        .@"session/subscribe", .@"session/unsubscribe",
    }) |method| client.served.insert(method);

    var writer = peer.writer(testing.io, &.{});
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_sessions(&.{
        .{ .id = "s_a", .title = "A", .status = .idle },
        .{ .id = "s_b", .title = "B", .status = .idle },
    });

    // Open s_a with a live subagent, then attach a /btw side tab s_a_btw.
    try writer.interface.writeAll(
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"last_seq\":1,\"snapshot\":{" ++
            "\"snapshot_seq\":1,\"session\":{\"id\":\"s_a\"," ++
            "\"status\":\"idle\",\"last_seq\":1}}}}\n",
    );
    try open_now(&app, &client, arena.allocator(), "s_a");
    try app.update_subagent(.{
        .session = "sub_btw",
        .state = "running",
        .role = "subagent",
        .name = "BTW run",
    });
    try app.btw.set("s_a", "s_a_btw");

    // Switch to s_a_btw: shares parent s_a's live subagent, and parent event updates it.
    try writer.interface.writeAll(
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"last_seq\":1,\"snapshot\":{" ++
            "\"snapshot_seq\":1,\"session\":{\"id\":\"s_a_btw\"," ++
            "\"status\":\"idle\",\"last_seq\":1}}}}\n",
    );
    try open_now(&app, &client, arena.allocator(), "s_a_btw");
    try testing.expect(app.subagents.find("sub_btw") != null);

    const parent_ev = try link.apply(&app, arena.allocator(), .{
        .event = .{
            .session = "s_a",
            .seq = 2,
            .type = .@"subagent.updated",
            .data = .{ .object = try subagent_event_object(
                arena.allocator(),
                "sub_btw",
                "sleeping",
                "BTW run",
            ) },
        },
    });
    try testing.expectEqual(ymir_client.timeline.Change.applied, parent_ev);
    try testing.expectEqual(
        subagent_tabs.State.sleeping,
        app.subagents.states[@backingInt(app.subagents.find("sub_btw").?)],
    );

    // Switch away from /btw tab to s_b: live subagent stashes under parent s_a.
    try writer.interface.writeAll(
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"last_seq\":1,\"snapshot\":{" ++
            "\"snapshot_seq\":1,\"session\":{\"id\":\"s_b\"," ++
            "\"status\":\"idle\",\"last_seq\":1}}}}\n",
    );
    try open_now(&app, &client, arena.allocator(), "s_b");
    try testing.expectEqual(
        subagent_tabs.State.sleeping,
        app.side.background.find_state("s_a", "sub_btw").?,
    );

    // Switch back to s_a_btw: live subagent seeds immediately from background.
    try writer.interface.writeAll(
        "{\"jsonrpc\":\"2.0\",\"id\":4,\"result\":{\"last_seq\":1,\"snapshot\":{" ++
            "\"snapshot_seq\":1,\"session\":{\"id\":\"s_a_btw\"," ++
            "\"status\":\"idle\",\"last_seq\":1}}}}\n",
    );
    try open_now(&app, &client, arena.allocator(), "s_a_btw");
    try testing.expect(app.subagents.find("sub_btw") != null);

    // Switch to parent s_a and verify an event tagged with s_a_btw routes symmetrically.
    try writer.interface.writeAll(
        "{\"jsonrpc\":\"2.0\",\"id\":5,\"result\":{\"last_seq\":1,\"snapshot\":{" ++
            "\"snapshot_seq\":1,\"session\":{\"id\":\"s_a\"," ++
            "\"status\":\"idle\",\"last_seq\":1}}}}\n",
    );
    try open_now(&app, &client, arena.allocator(), "s_a");
    const side_ev = try link.apply(&app, arena.allocator(), .{
        .event = .{
            .session = "s_a_btw",
            .seq = 3,
            .type = .@"subagent.updated",
            .data = .{ .object = try subagent_event_object(
                arena.allocator(),
                "sub_btw",
                "running",
                "BTW run",
            ) },
        },
    });
    try testing.expectEqual(ymir_client.timeline.Change.applied, side_ev);
    try testing.expectEqual(
        subagent_tabs.State.running,
        app.subagents.states[@backingInt(app.subagents.find("sub_btw").?)],
    );
}

test "link: palette_load dispatches asynchronously, dedupes in flight, and updates out of order" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var host: FakeHost = try .init(io);
    defer host.deinit(io);
    var client: Client = try .init(gpa, io, .{
        .name = "async-palette-load",
        .timeout_ms = TIMEOUT_MS,
    });
    defer client.deinit();
    try client.connect(host.path());
    var peer = try host.server.accept(io);
    defer peer.close(io);
    client.served = .empty;
    inline for (.{
        .@"commands/list",
        .@"model/list",
        .@"settings/schema",
        .@"x-ymir/providers/list",
        .@"settings/read",
        .@"skills/set",
    }) |method| client.served.insert(method);

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_sessions(&.{.{ .id = "s_1", .title = "One", .status = .idle }});
    try app.set_current("s_1");
    try app.palette.fill(gpa, .{}, .{ .models = &.{.{
        .provider = "cached",
        .id = "old-model",
        .name = "Cached Old",
    }} }, &.{});
    app.palette.open_footer(.model);

    // Perform dispatches phase-1 RPCs without waiting for any peer replies and keeps cached models.
    app.intent = .palette_load;
    try link.perform(&app, &client, arena, .{ .id = "p_1" });
    try testing.expect(app.palette_load.in_flight_for("s_1"));
    try testing.expect(client.has_async_tag(.commands_list, "s_1"));
    try testing.expect(app.palette.loaded);
    try testing.expectEqual(@as(usize, 1), app.palette.entries.items.len);
    const next_id_after_first = client.next_id;
    try testing.expectEqual(@as(i64, 6), next_id_after_first);

    // A second palette_load while in flight for the same session dedupes and sends nothing new.
    app.intent = .palette_load;
    try link.perform(&app, &client, arena, .{ .id = "p_1" });
    try testing.expectEqual(next_id_after_first, client.next_id);

    // Peer replies arrive out of order: settings/read (5), providers (4), models (2), schema (3),
    // commands/list (1). Schema enables model_tools and context phase-2 reads.
    var writer = peer.writer(io, &.{});
    try writer.interface.writeAll(
        "{\"jsonrpc\":\"2.0\",\"id\":5,\"result\":{\"settings\":[" ++
            "{\"key\":\"model\",\"value\":\"live/fresh-model\",\"scope\":\"session\"}]}}\n" ++
            "{\"jsonrpc\":\"2.0\",\"id\":4,\"result\":{\"providers\":[" ++
            "{\"id\":\"live\",\"name\":\"Live\",\"key_env\":\"LIVE_KEY\",\"key\":\"none\"}]," ++
            "\"env_file\":\"/state/env\"}}\n" ++
            "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"models\":[" ++
            "{\"provider\":\"live\",\"id\":\"fresh-model\"," ++
            "\"name\":\"Live Fresh\",\"context_window\":256000}]}}\n" ++
            "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"settings\":[" ++
            "{\"key\":\"tools_mode\",\"type\":\"string\",\"scopes\":[\"global\"]}," ++
            "{\"key\":\"tools_mode_models\",\"type\":\"object\",\"scopes\":[\"global\"]}," ++
            "{\"key\":\"context\",\"type\":\"object\",\"scopes\":[\"global\"]}]}}\n" ++
            "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"commands\":[" ++
            "{\"name\":\"help\",\"description\":\"Help\"}],\"skills\":[]}}\n",
    );

    var saw_change = false;
    for (0..50) |_| {
        if (try link.read_connected(&app, &client, arena, .{ .id = "p_1" })) saw_change = true;
        if (app.palette_load.core_applied and !app.palette_load.extra_pending.providers and
            !app.palette_load.extra_pending.settings) break;
        try io.sleep(.fromMilliseconds(2), .awake);
    }
    try testing.expect(saw_change);
    try testing.expect(app.palette_load.core_applied);
    try testing.expect(app.palette.shown and app.palette.level == .models);
    try testing.expectEqualStrings("Live Fresh", app.status.model_chip_name());
    try testing.expectEqual(@as(usize, 1), app.palette.providers.count);
    try testing.expect(app.palette.model_tools.supported);
    // Phase-2 model_tools (id 6) and context (id 7) were dispatched asynchronously.
    try testing.expectEqual(@as(i64, 8), client.next_id);
    try testing.expect(app.palette_load.in_flight_for("s_1"));

    // Reply to phase-2 requests out of order: context (7), model_tools (6).
    try writer.interface.writeAll(
        "{\"jsonrpc\":\"2.0\",\"id\":7,\"result\":{\"settings\":[" ++
            "{\"key\":\"context\",\"value\":{\"auto_compact\":true},\"scope\":\"global\"}]}}\n" ++
            "{\"jsonrpc\":\"2.0\",\"id\":6,\"result\":{\"settings\":[" ++
            "{\"key\":\"tools_mode\",\"value\":\"codemode\",\"scope\":\"global\"}]}}\n",
    );
    for (0..50) |_| {
        _ = try link.read_connected(&app, &client, arena, .{ .id = "p_1" });
        if (!app.palette_load.in_flight()) break;
        try io.sleep(.fromMilliseconds(2), .awake);
    }
    try testing.expect(!app.palette_load.in_flight());
    try testing.expect(!client.has_async(.commands_list));
    try testing.expect(app.palette.model_tools.ready);
}

test "link: async palette_load discards stale replies after session and project switches" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var host: FakeHost = try .init(io);
    defer host.deinit(io);
    var client: Client = try .init(gpa, io, .{
        .name = "async-palette-stale",
        .timeout_ms = TIMEOUT_MS,
    });
    defer client.deinit();
    try client.connect(host.path());
    var peer = try host.server.accept(io);
    defer peer.close(io);
    client.served = .empty;
    inline for (.{
        .@"session/subscribe",
        .@"commands/list",
        .@"model/list",
        .@"settings/schema",
        .@"settings/read",
    }) |method| client.served.insert(method);

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_sessions(&.{
        .{ .id = "s_a", .title = "A", .status = .idle },
        .{ .id = "s_b", .title = "B", .status = .idle },
    });
    try app.set_current("s_a");

    // Start async palette refresh for s_a (ids 1..4: commands, models, schema, settings).
    app.intent = .palette_load;
    try link.perform(&app, &client, arena, .{ .id = "p_1" });
    try testing.expect(app.palette_load.in_flight_for("s_a"));

    // Switch session to s_b before s_a replies arrive.
    try app.set_current("s_b");
    try testing.expect(!app.palette_load.in_flight());
    try testing.expect(!app.palette.loaded);

    // Late replies for s_a arrive on the socket: they must be discarded, never applied to s_b.
    var writer = peer.writer(io, &.{});
    try writer.interface.writeAll(
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"commands\":[" ++
            "{\"name\":\"stale\",\"description\":\"\"}],\"skills\":[]}}\n" ++
            "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"models\":[" ++
            "{\"provider\":\"stale\",\"id\":\"old\",\"name\":\"Stale Model\"}]}}\n" ++
            "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"settings\":[]}}\n" ++
            "{\"jsonrpc\":\"2.0\",\"id\":4,\"result\":{\"settings\":[" ++
            "{\"key\":\"model\",\"value\":\"stale/old\",\"scope\":\"session\"}]}}\n",
    );
    for (0..20) |_| {
        _ = try link.read_connected(&app, &client, arena, .{ .id = "p_1" });
        if (!client.has_async(.commands_list)) break;
        try io.sleep(.fromMilliseconds(2), .awake);
    }
    try testing.expect(!client.has_async(.commands_list));
    try testing.expect(!app.palette.loaded);
    try testing.expectEqual(@as(usize, 0), app.palette.entries.items.len);
    try testing.expectEqualStrings("", app.status.model());

    // Now test project switch on Start View (no open session): stale project model/list is ignored.
    try app.leave_session();
    app.set_project_root("/project-a");
    app.intent = .palette_load;
    try link.perform(&app, &client, arena, .{ .root = "/project-a" });
    const proj_a_id = client.catalog_id orelse return error.TestUnexpectedResult;

    // Switch project root before project A's reply arrives.
    app.set_project_root("/project-b");
    var stale_reply_buf: [256]u8 = undefined;
    const stale_reply = std.fmt.bufPrint(
        &stale_reply_buf,
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"models\":[" ++
            "{{\"provider\":\"proj-a\",\"id\":\"m1\",\"name\":\"Proj A\"}}]}}}}\n",
        .{proj_a_id},
    ) catch unreachable;
    try writer.interface.writeAll(stale_reply);
    for (0..20) |_| {
        _ = try link.read_connected(&app, &client, arena, .{ .root = "/project-b" });
        if (client.catalog_id == null) break;
        try io.sleep(.fromMilliseconds(2), .awake);
    }
    try testing.expect(client.catalog_id == null);
    try testing.expect(!app.palette.loaded);
    try testing.expectEqual(@as(usize, 0), app.palette.entries.items.len);
}

pub fn find_async_id(
    client: *const Client,
    kind: ymir_client.client.AsyncKind,
    tag: []const u8,
) ?i64 {
    for (client.async_slots) |slot| {
        if (!slot.active or slot.kind != kind) continue;
        if (std.mem.eql(u8, slot.tag_buf[0..slot.tag_len], tag)) return slot.id;
    }
    return null;
}

test "link: async session/items deduplicates in-flight and discards stale replies" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var host: FakeHost = try .init(io);
    defer host.deinit(io);
    var client: Client = try .init(gpa, io, .{ .name = "items-async", .timeout_ms = TIMEOUT_MS });
    defer client.deinit();
    try client.connect(host.path());
    var peer = try host.server.accept(io);
    defer peer.close(io);
    client.served = .empty;
    client.served.insert(.@"session/items");

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const snap_a = try std.json.parseFromSliceLeaky(
        ymir_client.wire.Snapshot,
        arena,
        "{\"snapshot_seq\":10,\"session\":{\"id\":\"s_a\",\"status\":\"idle\",\"last_seq\":10}," ++
            "\"items\":[{\"id\":\"i_10\",\"kind\":\"user_message\",\"status\":\"completed\"," ++
            "\"data\":{\"text\":\"Current A\"}}],\"history_cursor\":\"10\"}",
        .{ .ignore_unknown_fields = true },
    );
    const snap_b = try std.json.parseFromSliceLeaky(
        ymir_client.wire.Snapshot,
        arena,
        "{\"snapshot_seq\":2,\"session\":{\"id\":\"s_b\",\"status\":\"idle\",\"last_seq\":2}," ++
            "\"items\":[{\"id\":\"i_b1\",\"kind\":\"user_message\",\"status\":\"completed\"," ++
            "\"data\":{\"text\":\"Current B\"}}],\"history_cursor\":\"2\"}",
        .{ .ignore_unknown_fields = true },
    );

    var app: App = .init(gpa);
    defer app.deinit();
    try app.load_current(arena, "s_a", &snap_a, .existing);

    // First dispatch sends session/items non-blockingly; second dispatch deduplicates.
    try testing.expect(try link.begin_older_items_async(&app, &client, .session));
    try testing.expect(!try link.begin_older_items_async(&app, &client, .session));
    const req_id = find_async_id(&client, .session_items, "s_a").?;
    try testing.expectEqual(@as(i64, 1), req_id);

    // User switches rapidly to s_b before s_a's reply arrives.
    try app.load_current(arena, "s_b", &snap_b, .existing);
    var writer = peer.writer(io, &.{});
    try writer.interface.writeAll(
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"items\":[" ++
            "{\"id\":\"i_old\",\"kind\":\"user_message\",\"status\":\"completed\"," ++
            "\"data\":{\"text\":\"Stale A\"}}],\"next\":\"5\"}}\n",
    );
    try settle_async_kind(&app, &client, arena, .{ .id = "p_1" }, .session_items);
    // Stale reply for s_a is discarded without mutating s_b's timeline.
    try testing.expectEqual(@as(u32, 1), app.timeline.row_count());
    try testing.expectEqualStrings("Current B", app.timeline.row(0).body);
}

test "link: async queue/list and settings/read deduplicate and discard stale replies" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var host: FakeHost = try .init(io);
    defer host.deinit(io);
    var client: Client = try .init(gpa, io, .{ .name = "qs-async", .timeout_ms = TIMEOUT_MS });
    defer client.deinit();
    try client.connect(host.path());
    var peer = try host.server.accept(io);
    defer peer.close(io);
    client.served = .empty;
    client.served.insert(.@"queue/list");
    client.served.insert(.@"settings/read");

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_current("s_1");

    // Dispatch queue/list and settings/read non-blockingly and verify dedup.
    try testing.expect(try link.begin_queue_list_async(&app, &client, "s_1"));
    try testing.expect(!try link.begin_queue_list_async(&app, &client, "s_1"));
    try testing.expect(try link.begin_settings_read_async(&app, &client, "s_1"));
    try testing.expect(!try link.begin_settings_read_async(&app, &client, "s_1"));
    const q_id = find_async_id(&client, .queue_list, "s_1").?;
    const s_id = find_async_id(&client, .settings_read, "s_1").?;
    var writer = peer.writer(io, &.{});
    var buf: [512]u8 = undefined;
    const replies = try std.fmt.bufPrint(
        &buf,
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"queue\":[" ++
            "{{\"id\":\"q_1\",\"text\":\"queued msg\",\"mode\":\"queue\"}}]}}}}\n" ++
            "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"settings\":[" ++
            "{{\"key\":\"thinking\",\"scope\":\"session\",\"value\":\"high\"}}]}}}}\n",
        .{ q_id, s_id },
    );
    try writer.interface.writeAll(replies);
    try settle_async_kind(&app, &client, arena, .{ .id = "p_1" }, .queue_list);
    try settle_async_kind(&app, &client, arena, .{ .id = "p_1" }, .settings_read);
    try testing.expectEqual(@as(u32, 1), app.pending.count);
    const status_file = @import("../layouts/status/status.zig");
    try testing.expectEqualStrings(
        "high",
        app.status.value_name(status_file.THINKING_SETTING).?,
    );

    // Switch away before a new queue/list + settings/read reply arrives: stale replies are dropped.
    try testing.expect(try link.begin_queue_list_async(&app, &client, "s_1"));
    try testing.expect(try link.begin_settings_read_async(&app, &client, "s_1"));
    const stale_q = find_async_id(&client, .queue_list, "s_1").?;
    const stale_s = find_async_id(&client, .settings_read, "s_1").?;
    try app.set_current("s_2");

    const stale_replies = try std.fmt.bufPrint(
        &buf,
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"queue\":[" ++
            "{{\"id\":\"q_stale\",\"text\":\"should not land\",\"mode\":\"queue\"}}]}}}}\n" ++
            "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"settings\":[" ++
            "{{\"key\":\"thinking\",\"scope\":\"session\",\"value\":\"low\"}}]}}}}\n",
        .{ stale_q, stale_s },
    );
    try writer.interface.writeAll(stale_replies);
    try settle_async_kind(&app, &client, arena, .{ .id = "p_1" }, .queue_list);
    try settle_async_kind(&app, &client, arena, .{ .id = "p_1" }, .settings_read);
    try testing.expectEqual(@as(u32, 0), app.pending.count);
    try testing.expectEqual(
        @as(?[]const u8, null),
        app.status.value_name(status_file.THINKING_SETTING),
    );
}

test "link: async project/sessions pagination and project draft read discard stale replies" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var host: FakeHost = try .init(io);
    defer host.deinit(io);
    var client: Client = try .init(gpa, io, .{ .name = "proj-async", .timeout_ms = TIMEOUT_MS });
    defer client.deinit();
    try client.connect(host.path());
    var peer = try host.server.accept(io);
    defer peer.close(io);
    client.served = .empty;
    client.served.insert(.@"project/sessions");
    client.served.insert(.@"settings/read");

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_sessions(&.{
        .{ .id = "s_1", .title = "First", .status = .idle },
    });
    app.side.projects[0].paging.set_cursor("cur_1");

    // The page that the sidebar wants goes out once and does not block.
    app.side.projects[0].paging.request = .wanted;
    _ = try link.poll_sessions(&app, &client, .{ .id = "p_1" }, 0);
    _ = try link.poll_sessions(&app, &client, .{ .id = "p_1" }, 0);
    try testing.expectEqual(.loading, app.side.projects[0].paging.request);
    const more_id = find_async_id(&client, .more_sessions, "cur_1").?;

    // Start async project draft read while on start view (no open session).
    try testing.expect(try link.begin_project_draft_async(&app, &client, .{ .id = "p_1" }));
    try testing.expect(!try link.begin_project_draft_async(&app, &client, .{ .id = "p_1" }));
    const draft_id = find_async_id(&client, .project_draft_read, "p_1").?;

    var writer = peer.writer(io, &.{});
    var buf: [512]u8 = undefined;
    const replies = try std.fmt.bufPrint(
        &buf,
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"sessions\":[" ++
            "{{\"id\":\"s_2\",\"title\":\"Second\",\"status\":\"idle\"}}]," ++
            "\"next\":\"cur_2\"}}}}\n" ++
            "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"settings\":[" ++
            "{{\"key\":\"model\",\"scope\":\"project\",\"value\":\"fake/draft\"}}]}}}}\n",
        .{ more_id, draft_id },
    );
    try writer.interface.writeAll(replies);
    try settle_async_kind(&app, &client, arena, .{ .id = "p_1" }, .more_sessions);
    try settle_async_kind(&app, &client, arena, .{ .id = "p_1" }, .project_draft_read);
    try testing.expectEqual(@as(u32, 2), app.session_count());
    try testing.expectEqualStrings("cur_2", app.side.projects[0].paging.cursor().?);
    try testing.expectEqualStrings("fake/draft", app.status.model());

    // A stale project draft reply arriving after opening a session is discarded.
    try testing.expect(try link.begin_project_draft_async(&app, &client, .{ .id = "p_1" }));
    const stale_draft_id = find_async_id(&client, .project_draft_read, "p_1").?;
    try app.set_current("s_2");
    const stale_reply = try std.fmt.bufPrint(
        &buf,
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"settings\":[" ++
            "{{\"key\":\"model\",\"scope\":\"project\",\"value\":\"stale/model\"}}]}}}}\n",
        .{stale_draft_id},
    );
    try writer.interface.writeAll(stale_reply);
    try settle_async_kind(&app, &client, arena, .{ .id = "p_1" }, .project_draft_read);
    try testing.expectEqualStrings("", app.status.model());
}

/// A client on a fake host for the session list requests, with the replies of the test.
const ListRig = struct {
    host: FakeHost,
    client: Client,
    peer: std.Io.net.Stream,
    arena: std.heap.ArenaAllocator,
    app: App,

    const PROJECT: link.Project = .{ .id = "p_1" };

    /// Fills `rig` in place: the client keeps its address.
    fn open(rig: *ListRig) !void {
        const io = testing.io;
        rig.host = try .init(io);
        errdefer rig.host.deinit(io);
        rig.client = try .init(testing.allocator, io, .{
            .name = "list-rig",
            .timeout_ms = TIMEOUT_MS,
        });
        errdefer rig.client.deinit();
        try rig.client.connect(rig.host.path());
        rig.peer = try rig.host.server.accept(io);
        rig.client.served = .empty;
        rig.client.served.insert(.@"project/sessions");
        rig.client.served.insert(.@"x-ymir/sessions/find");
        rig.arena = .init(testing.allocator);
        rig.app = .init(testing.allocator);
    }

    fn close(rig: *ListRig) void {
        rig.app.deinit();
        rig.arena.deinit();
        rig.peer.close(testing.io);
        rig.client.deinit();
        rig.host.deinit(testing.io);
    }

    fn poll(rig: *ListRig, now_ms: u64) !void {
        _ = try link.poll_sessions(&rig.app, &rig.client, PROJECT, now_ms);
    }

    fn reply(rig: *ListRig, id: i64, sessions: []const u8) !void {
        var buffer: [512]u8 = undefined;
        const line = try std.mem.print(
            &buffer,
            "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"sessions\":[{s}]}}}}\n",
            .{ id, sessions },
        );
        var writer = rig.peer.writer(testing.io, &.{});
        try writer.interface.writeAll(line);
    }

    fn settle(rig: *ListRig, kind: ymir_client.client.AsyncKind) !void {
        try settle_async_kind(&rig.app, &rig.client, rig.arena.allocator(), PROJECT, kind);
    }
};

test "link: a pin older than the first page is asked for by id; a deleted one gives no row" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var rig: ListRig = undefined;
    try rig.open();
    defer rig.close();
    const pins = &rig.app.ui_state.pinned_sessions;
    for ([_][]const u8{ "s_new", "s_old", "s_gone" }) |id| {
        try state_file.add_pin(testing.allocator, pins, id);
    }
    const page = [_]ymir_client.wire.SessionSummary{
        .{ .id = "s_new", .status = .idle, .last_active = "2026-11-21T09:00:00.000Z" },
    };
    try rig.app.refresh_sessions(&page, 0, "1763715600000:s_new");
    try rig.poll(0);
    const id = find_async_id(&rig.client, .pinned_sessions, "").?;
    try rig.reply(id, "{\"id\":\"s_old\",\"title\":\"Old\",\"status\":\"idle\"," ++
        "\"last_active\":\"2024-01-01T09:00:00.000Z\"}");
    try rig.settle(.pinned_sessions);
    try testing.expectEqual(2, rig.app.session_count());
    try testing.expect(sidebar.session_pinned(&rig.app, rig.app.find_session("s_old").?));
    // The deleted one is not asked for again and again.
    try rig.poll(0);
    try testing.expect(!rig.client.has_async(.pinned_sessions));
    // A later first page keeps the old pin.
    try rig.app.refresh_sessions(&page, 0, "1763715600000:s_new");
    try testing.expect(rig.app.find_session("s_old") != null);
    // So does one that the host gave no time for.
    try rig.app.append_sessions(&.{.{ .id = "s_undated", .status = .idle }}, 0);
    try rig.app.refresh_sessions(&page, 0, "1763715600000:s_new");
    try testing.expect(rig.app.find_session("s_undated") != null);
}

/// The host of `ListRig` with 17 projects: the last one has the session that `kind` asks for, and
/// refuses the first `refusals` requests. Returns the most requests that were out at a time.
fn serve_finds(rig: *ListRig, kind: ymir_client.client.AsyncKind, refusals: u32) !u32 {
    const ROUNDS_MAX = 100;
    var left = refusals;
    var most: u32 = 0;
    var now_ms: u64 = rig.app.session_search.due_ms;
    for (0..ROUNDS_MAX) |_| {
        try rig.poll(now_ms);
        var out: u32 = 0;
        for (rig.client.async_slots) |slot| {
            if (!slot.active or slot.kind != kind) continue;
            out += 1;
            if (slot.aux_u8 != 16) {
                try rig.reply(slot.id, "");
            } else if (left > 0) {
                left -= 1;
                var buffer: [256]u8 = undefined;
                var writer = rig.peer.writer(testing.io, &.{});
                try writer.interface.writeAll(try std.mem.print(
                    &buffer,
                    "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"error\":{{\"code\":-32000," ++
                        "\"message\":\"too many reads\"}}}}\n",
                    .{slot.id},
                ));
            } else {
                try rig.reply(slot.id, "{\"id\":\"s_old\",\"title\":\"Old\",\"status\":\"idle\"}");
            }
        }
        most = @max(most, out);
        if (out > 0) {
            try rig.settle(kind);
        } else {
            now_ms += link.sessions_wait_ms(&rig.app, &rig.client, now_ms) orelse return most;
        }
    }
    return error.NoEnd;
}

fn open_projects(rig: *ListRig) !void {
    try rig.open();
    errdefer rig.close();
    const side = &rig.app.side;
    side.project_count = 17;
    for (side.projects[0..17], 0..) |*project, index| {
        var buffer: [16]u8 = undefined;
        project.cwd.set(try std.mem.print(&buffer, "/repo/p{d}", .{index}));
        project.paging.listed = true;
    }
}

test "link: 17 projects: a refused read of a pin is asked for again, a few at a time" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var rig: ListRig = undefined;
    try open_projects(&rig);
    defer rig.close();
    try state_file.add_pin(testing.allocator, &rig.app.ui_state.pinned_sessions, "s_old");
    const read = &rig.app.side.projects[16].paging.pins;

    // No reply is good: the read ends, and the section can tell of it.
    try testing.expectEqual(link.FINDS_MAX, try serve_finds(&rig, .pinned_sessions, 100));
    try testing.expectEqual(.failed, read.state);
    try testing.expectEqual(null, rig.app.find_session("s_old"));

    // One refusal, and one request that its link lost.
    read.* = .start;
    try rig.poll(0);
    rig.client.cancel_async(.pinned_sessions);
    _ = try serve_finds(&rig, .pinned_sessions, 1);
    const index = rig.app.find_session("s_old") orelse return error.PinLost;
    try testing.expectEqual(16, rig.app.sessions.items[index].project);
    try testing.expectEqual(0, rig.app.toasts.count);
}

test "link: 17 projects: a refused search is asked for again, a few at a time" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var rig: ListRig = undefined;
    try open_projects(&rig);
    defer rig.close();
    const search = &rig.app.session_search;
    _ = search.set_query("ol", 0);
    try testing.expectEqual(link.FINDS_MAX, try serve_finds(&rig, .find_sessions, 100));
    try testing.expectEqual(.failed, search.state);
    try testing.expectEqual(0, rig.app.session_count());

    _ = search.set_query("old", 0);
    _ = try serve_finds(&rig, .find_sessions, 1);
    try testing.expectEqual(.done, search.state);
    try testing.expect(rig.app.find_session("s_old") != null);
}

test "link: a search finds a session that is not loaded; the reply to an older text is dropped" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var rig: ListRig = undefined;
    try rig.open();
    defer rig.close();
    const search = &rig.app.session_search;
    _ = search.set_query("inv", 0);
    try rig.poll(0);
    try testing.expect(!rig.client.has_async(.find_sessions));
    try rig.poll(search.due_ms);
    const old = find_async_id(&rig.client, .find_sessions, "inv").?;
    // The text changes while the first request is out.
    _ = search.set_query("invoice", 1000);
    try rig.reply(old, "{\"id\":\"s_inv\",\"title\":\"Inventory\",\"status\":\"idle\"}");
    try rig.settle(.find_sessions);
    try testing.expectEqual(0, rig.app.session_count());
    try testing.expectEqual(.waiting, search.state);
    try rig.poll(search.due_ms);
    const id = find_async_id(&rig.client, .find_sessions, "invoice").?;
    try rig.reply(id, "{\"id\":\"s_1\",\"title\":\"Invoice migration\",\"status\":\"idle\"}");
    try rig.settle(.find_sessions);
    try rig.poll(search.due_ms);
    try testing.expectEqual(.done, search.state);
    try testing.expectEqualStrings("Invoice migration", rig.app.session_title(0));
}

test "link: a host with no session search leaves the loaded rows and gives no error" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var rig: ListRig = undefined;
    try rig.open();
    defer rig.close();
    rig.client.served.remove(.@"x-ymir/sessions/find");
    try state_file.add_pin(testing.allocator, &rig.app.ui_state.pinned_sessions, "s_old");
    try rig.app.refresh_sessions(&.{.{ .id = "s_1", .status = .idle }}, 0, null);
    _ = rig.app.session_search.set_query("old", 0);
    try rig.poll(rig.app.session_search.due_ms);
    try testing.expect(!rig.client.has_async(.find_sessions));
    try testing.expect(!rig.client.has_async(.pinned_sessions));
    try testing.expectEqual(.unsupported, rig.app.session_search.state);
    try testing.expectEqual(1, rig.app.session_count());
    try testing.expectEqual(0, rig.app.toasts.count);
}
test "link: async vcs/diff routes via async_slots and discards stale reply on session switch" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var host: FakeHost = try .init(io);
    defer host.deinit(io);
    var client: Client = try .init(gpa, io, .{ .name = "diff-async", .timeout_ms = TIMEOUT_MS });
    defer client.deinit();
    try client.connect(host.path());
    var peer = try host.server.accept(io);
    defer peer.close(io);
    client.served = .empty;
    client.served.insert(.@"vcs/diff");

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_current("s_a");
    app.diff.pick = .uncommitted;

    // Trigger load_diff via intent -> dispatched on async_slots as .vcs_diff.
    app.intent = .load_diff;
    try link.perform(&app, &client, arena, .{ .id = "p_1" });
    const diff_id = find_async_id(&client, .vcs_diff, "s_a").?;
    try testing.expect(client.diff_wait_ms() != null);
    // Switch session to s_b before s_a's diff arrives: stale reply must be discarded.
    try app.set_current("s_b");
    var writer = peer.writer(io, &.{});
    var reply_buf: [512]u8 = undefined;
    const stale_diff = try std.fmt.bufPrint(
        &reply_buf,
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"diff\":\"\"," ++
            "\"files\":[{{\"path\":\"stale.zig\",\"status\":\"modified\",\"added\":1}}]}}}}\n",
        .{diff_id},
    );
    try writer.interface.writeAll(stale_diff);
    try settle_async_kind(&app, &client, arena, .{ .id = "p_1" }, .vcs_diff);
    try testing.expectEqual(@as(u32, 0), app.diff.count);
}

test "link: warm session cache hit restores instantly without blocking IPC and runs delta sync" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var host: FakeHost = try .init(io);
    defer host.deinit(io);
    var client: Client = try .init(gpa, io, .{ .name = "warm-hit", .timeout_ms = TIMEOUT_MS });
    defer client.deinit();
    try client.connect(host.path());
    var peer = try host.server.accept(io);
    defer peer.close(io);
    client.served = .empty;
    client.served.insert(.@"session/subscribe");
    client.served.insert(.@"session/unsubscribe");

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_sessions(&.{
        .{ .id = "s_1", .title = "Session One", .status = .idle },
        .{ .id = "s_2", .title = "Session Two", .status = .idle },
    });

    var writer = peer.writer(io, &.{});
    var req_buf: [2048]u8 = undefined;
    var reader = peer.reader(io, &req_buf);

    // 1. Cold open s_1 (id 1): arms 150 ms hold (no previous session yet) and settles.
    try writer.interface.writeAll(
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"last_seq\":2,\"snapshot\":{" ++
            "\"snapshot_seq\":2,\"session\":{\"id\":\"s_1\",\"title\":\"Session One\"," ++
            "\"status\":\"idle\",\"last_seq\":2},\"items\":[" ++
            "{\"id\":\"i_1\",\"kind\":\"user_message\",\"status\":\"completed\"," ++
            "\"data\":{\"text\":\"Hello from S1\"}}]}}}\n",
    );
    try open_now(&app, &client, arena, "s_1");
    try testing.expectEqualStrings("s_1", app.current().?);
    try testing.expectEqual(@as(u32, 1), app.timeline.row_count());
    _ = try reader.interface.takeDelimiterExclusive('\n');
    reader.interface.toss(1);

    // 2. Cold switch s_1 -> s_2 at t = 1000 ms: holds s_1 for 150 ms before s_2 arrives.
    app.toasts.live_ms = 1000;
    try link.open_sidebar(&app, &client, arena, "s_2");
    try testing.expect(app.should_hold_previous(1000));
    try testing.expect(app.should_hold_previous(1149));
    try testing.expect(!app.should_hold_previous(1150));
    try testing.expectEqualStrings("s_1", app.current().?);
    try testing.expectEqualStrings("s_2", app.warm_sessions.pending_target().?);

    // s_2 subscribe reply arrives -> hold clears, s_1 is stashed in warm_sessions.
    try writer.interface.writeAll(
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"last_seq\":1,\"snapshot\":{" ++
            "\"snapshot_seq\":1,\"session\":{\"id\":\"s_2\",\"title\":\"Session Two\"," ++
            "\"status\":\"idle\",\"last_seq\":1},\"items\":[" ++
            "{\"id\":\"i_2\",\"kind\":\"user_message\",\"status\":\"completed\"," ++
            "\"data\":{\"text\":\"Hello from S2\"}}]}}}\n",
    );
    try settle_open(&app, &client, arena);
    try testing.expect(!app.should_hold_previous(1050));
    try testing.expectEqualStrings("s_2", app.current().?);
    try testing.expect(app.warm_sessions.contains("s_1"));
    _ = try reader.interface.takeDelimiterExclusive('\n');
    reader.interface.toss(1);

    // 3. Warm switch s_2 -> s_1 WITHOUT writing ANY host reply yet!
    // Must restore s_1's timeline immediately with zero blocking IPC and stash s_2.
    try link.open_sidebar(&app, &client, arena, "s_1");
    try testing.expectEqual(@as(?@TypeOf(app.opening.?), null), app.opening);
    try testing.expect(!app.should_hold_previous(1050));
    try testing.expectEqualStrings("s_1", app.current().?);
    try testing.expectEqual(@as(u32, 1), app.timeline.row_count());
    try testing.expectEqualStrings("Hello from S1", app.timeline.row(0).body);
    try testing.expect(app.warm_sessions.contains("s_2"));

    // Verify background delta sync went out with after_seq=2 and snapshot="none".
    const delta_req = try reader.interface.takeDelimiterExclusive('\n');
    reader.interface.toss(1);
    try testing.expect(std.mem.find(u8, delta_req, "\"method\":\"session/subscribe\"") != null);
    try testing.expect(std.mem.find(u8, delta_req, "\"after_seq\":2") != null);
    try testing.expect(std.mem.find(u8, delta_req, "\"snapshot\":\"none\"") != null);

    // Delta reply + new live event arrive after the warm restore and reconcile seamlessly.
    const delta_id = find_async_id(&client, .warm_delta_sync, "s_1").?;
    var buf: [512]u8 = undefined;
    const delta_reply = try std.fmt.bufPrint(
        &buf,
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"last_seq\":3}}}}\n" ++
            "{{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{{\"session\":\"s_1\"," ++
            "\"seq\":3,\"type\":\"item.completed\",\"data\":{{\"id\":\"i_3\"," ++
            "\"kind\":\"agent_message\",\"status\":\"completed\"," ++
            "\"data\":{{\"text\":\"Delta reply\"}}}}}}}}\n",
        .{delta_id},
    );
    try writer.interface.writeAll(delta_reply);
    try settle_async_kind(&app, &client, arena, .{ .root = "/repo" }, .warm_delta_sync);
    // Pump the live event right after the delta reply.
    for (0..20) |_| {
        if (app.timeline.row_count() >= 2) break;
        _ = try link.read_connected(&app, &client, arena, .{ .root = "/repo" });
        try io.sleep(.fromMilliseconds(2), .awake);
    }
    try testing.expectEqual(@as(u32, 2), app.timeline.row_count());
    try testing.expectEqualStrings("Delta reply", app.timeline.row(1).body);
}

test "link: timed-out session/subscribe keeps opening, shows one state, unblocks async slots" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var host: FakeHost = try .init(io);
    defer host.deinit(io);
    var client: Client = try .init(gpa, io, .{ .name = "open-timeout", .timeout_ms = 25 });
    defer client.deinit();
    try client.connect(host.path());
    var peer = try host.server.accept(io);
    defer peer.close(io);
    client.served = .empty;
    client.served.insert(.@"session/subscribe");

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_sessions(&.{
        .{ .id = "s_timeout", .title = "Slow session", .status = .idle },
    });

    try link.open_sidebar(&app, &client, arena, "s_timeout");
    try testing.expect(app.opening != null);
    try io.sleep(.fromMilliseconds(40), .awake);

    const changed = try link.read_connected(&app, &client, arena, .{ .root = "/repo" });
    try testing.expect(changed);
    // The late reply still opens the session; until then the slot is not in front of the others.
    try testing.expect(app.opening != null);
    try testing.expect(client.has_async_tag(.session_subscribe, "s_timeout"));
    try testing.expect(client.peek_async() == null);
    try testing.expectEqualStrings(link.HOST_SILENT, app.composer.notice());
}

test "link: failed start_chat resets start_phase so Start chat does not stay stuck" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var host: FakeHost = try .init(io);
    defer host.deinit(io);
    var client: Client = try .init(gpa, io, .{
        .name = "start-chat-fail",
        .timeout_ms = TIMEOUT_MS,
    });
    defer client.deinit();
    try client.connect(host.path());
    var peer = try host.server.accept(io);
    defer peer.close(io);
    client.served = .empty;
    client.served.insert(.@"session/create");

    var writer = peer.writer(io, &.{});
    try writer.interface.writeAll(
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32602," ++
            "\"message\":\"root: not a project folder\"}}\n",
    );

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var app: App = .init(gpa);
    defer app.deinit();
    app.start_worktree.start_phase = .starting_session;
    app.ask(.start_chat);

    try link.perform(&app, &client, arena_state.allocator(), .{ .root = "/Users/example" });
    try testing.expectEqual(.idle, app.start_worktree.start_phase);
    try testing.expect(!app.start_worktree.busy);
    try testing.expect(app.current() == null);
    try testing.expect(app.composer.notice().len > 0);
}

test "link: worktree list dispatches once in flight and does not starve open_sidebar" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var host: FakeHost = try .init(io);
    defer host.deinit(io);
    var client: Client = try .init(gpa, io, .{
        .name = "wt-no-flood",
        .timeout_ms = TIMEOUT_MS,
    });
    defer client.deinit();
    try client.connect(host.path());
    var peer = try host.server.accept(io);
    defer peer.close(io);
    client.served = .empty;
    client.served.insert(.@"x-ymir/worktree/list");
    client.served.insert(.@"session/subscribe");

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_sessions(&.{
        .{ .id = "s_fast", .title = "Fast session", .status = .idle },
    });
    app.start_worktree.request_list();

    // First perform dispatches exactly one x-ymir/worktree/list and moves to .loading.
    try testing.expect(link.has_pending_work(&app));
    try link.perform(&app, &client, arena, .{ .root = "/repo" });
    try testing.expect(!link.has_pending_work(&app));
    try testing.expectEqual(.loading, app.start_worktree.list_state);

    // A second perform while still waiting for the reply must not dispatch another list RPC.
    try link.perform(&app, &client, arena, .{ .root = "/repo" });
    try testing.expect(!link.has_pending_work(&app));
    try testing.expectEqual(.loading, app.start_worktree.list_state);
    // Opening a session from the sidebar sends session/subscribe immediately behind that list.
    app.ask(.{ .open = 0 });
    try link.perform(&app, &client, arena, .{ .root = "/repo" });

    var read_buf: [2048]u8 = undefined;
    var reader = peer.reader(io, &read_buf);
    const line1 = try reader.interface.takeDelimiter('\n') orelse
        return error.TestUnexpectedResult;
    try testing.expect(std.mem.find(u8, line1, "\"method\":\"x-ymir/worktree/list\"") != null);

    const line2 = try reader.interface.takeDelimiter('\n') orelse
        return error.TestUnexpectedResult;
    try testing.expect(std.mem.find(u8, line2, "\"method\":\"session/subscribe\"") != null);
    link.mark_disconnected(&app, &client);
    try testing.expectEqual(.idle, app.start_worktree.list_state);
}

test "link: cold submit does not block UI, queues follow-up, diff starts before catalog" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var host: FakeHost = try .init(io);
    defer host.deinit(io);
    var client: Client = try .init(gpa, io, .{
        .name = "cold-submit-test",
        .timeout_ms = TIMEOUT_MS,
    });
    defer client.deinit();
    try client.connect(host.path());
    var peer = try host.server.accept(io);
    defer peer.close(io);
    client.served = .empty;
    inline for (.{
        .@"session/subscribe", .@"model/list", .@"turn/start", .@"vcs/diff",
    }) |method| client.served.insert(method);

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_sessions(&.{
        .{ .id = "s_cold", .title = "Cold session", .status = .idle },
    });

    var writer = peer.writer(io, &.{});
    try writer.interface.writeAll(
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"last_seq\":0,\"snapshot\":{" ++
            "\"snapshot_seq\":0,\"session\":{\"id\":\"s_cold\"," ++
            "\"status\":\"idle\",\"last_seq\":0}}}}\n",
    );
    try writer.interface.flush();
    try open_now(&app, &client, arena, "s_cold");
    try testing.expect(app.open_details != null);
    try testing.expect(client.catalog_wait_ms().? > 0);

    // First idle perform arms diff_pending immediately without waiting for model/list.
    try link.perform(&app, &client, arena, .{ .root = "/repo" });
    try testing.expectEqual(null, app.open_details);
    try testing.expect(app.diff_pending);
    app.diff_pending = false;

    // Submit while runner has not replied yet returns immediately, renders as a user message
    // in the timeline (not in the local queue), and keeps the composer free.
    app.composer.set_text("first while cold");
    app.ask(.{ .submit = .queue });
    try link.perform(&app, &client, arena, .{ .root = "/repo" });
    try testing.expectEqualStrings("", app.composer.text());
    try testing.expect(app.prompt_wait);
    try testing.expect(app.has_pending_turn_start("s_cold"));
    try testing.expectEqual(@as(u32, 0), app.local_queue().?.count);
    try testing.expectEqual(@as(u32, 1), app.timeline.row_count());
    try testing.expectEqual(.user_message, app.timeline.row(0).kind);
    try testing.expectEqualStrings("first while cold", app.timeline.row(0).body);

    // Second prompt sent immediately while first is in flight queues locally without blocking.
    app.composer.set_text("second queued right away");
    app.ask(.{ .submit = .queue });
    try link.perform(&app, &client, arena, .{ .root = "/repo" });
    try testing.expectEqualStrings("", app.composer.text());
    try testing.expectEqual(@as(u32, 1), app.local_queue().?.count);
    try testing.expectEqualStrings("second queued right away", app.local_queue().?.text(0));

    var read_buf: [4096]u8 = undefined;
    var reader = peer.reader(io, &read_buf);
    _ = try reader.interface.takeDelimiter('\n');
    _ = try reader.interface.takeDelimiter('\n');
    const turn_req = try reader.interface.takeDelimiter('\n') orelse
        return error.TestUnexpectedResult;
    try testing.expect(std.mem.find(u8, turn_req, "\"method\":\"turn/start\"") != null);
    try testing.expect(std.mem.find(u8, turn_req, "first while cold") != null);

    // Runner replies to turn/start; drain_async settles first prompt and leaves second queued.
    const turn_slot = app.queues.slot_for(app.current().?).?;
    const turn_id = turn_slot.turn_start.?.request_id;
    const reply_line = try std.fmt.allocPrint(
        arena,
        "{{\"jsonrpc\":\"2.0\",\"id\":{d}," ++
            "\"result\":{{\"item\":\"u_1\",\"queued\":false,\"seq\":1}}}}\n",
        .{turn_id},
    );
    try writer.interface.writeAll(reply_line);
    try writer.interface.flush();
    try settle_async_kind(&app, &client, arena, .{ .root = "/repo" }, .turn_start);
    try testing.expect(!app.prompt_wait);
    try testing.expect(!app.has_pending_turn_start("s_cold"));
    try testing.expectEqual(@as(u32, 1), app.timeline.row_count());
    try testing.expectEqualStrings("u_1", app.timeline.row(0).id);
    try testing.expectEqualStrings("first while cold", app.timeline.row(0).body);
    try testing.expectEqual(@as(u32, 1), app.local_queue().?.count);
    try testing.expectEqualStrings("second queued right away", app.local_queue().?.text(0));
}

test "link: a repeated open of a session waits for its late first subscribe" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var host = try FakeHost.init(testing.io);
    defer host.deinit(testing.io);
    var client: Client = try .init(gpa, testing.io, .{ .name = "open-twice", .timeout_ms = 20 });
    defer client.deinit();
    try client.connect(host.path());
    client.served.insert(.@"session/subscribe");
    var peer = try host.server.accept(testing.io);
    defer peer.close(testing.io);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var app: App = .init(gpa);
    defer app.deinit();

    const request = client.next_id;
    try link.open_sidebar(&app, &client, arena, "s_1");
    try link.open_sidebar(&app, &client, arena, "s_1");
    try testing.expectEqual(request + 1, client.next_id);
    try testing.io.sleep(.fromMilliseconds(30), .awake);
    const log_level = testing.log_level;
    testing.log_level = .err;
    defer testing.log_level = log_level;
    _ = try link.drain_async(&app, &client, arena, .{ .root = "/repo" });
    try testing.expectEqualStrings(link.HOST_SILENT, app.composer.notice());

    var writer = peer.writer(testing.io, &.{});
    try writer.interface.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"last_seq\":3," ++
        "\"snapshot\":{{\"snapshot_seq\":3,\"session\":{{\"id\":\"s_1\"," ++
        "\"status\":\"idle\",\"last_seq\":3}}}}}}}}\n", .{request});
    try settle_open(&app, &client, arena);
    try testing.expectEqualStrings("s_1", app.current() orelse return error.NotOpen);
    try testing.expectEqualStrings("", app.composer.notice());
}

/// A connected client whose host never answers by itself.
const SilentHost = struct {
    host: FakeHost,
    client: Client,
    peer: std.Io.net.Stream,
    app: App,

    fn init(s: *SilentHost, timeout_ms: u32) !void {
        s.host = try .init(testing.io);
        errdefer s.host.deinit(testing.io);
        s.client = try .init(testing.allocator, testing.io, .{
            .name = "silent-host",
            .timeout_ms = timeout_ms,
        });
        errdefer s.client.deinit();
        try s.client.connect(s.host.path());
        s.client.served.insert(.@"session/subscribe");
        s.peer = try s.host.server.accept(testing.io);
        s.app = .init(testing.allocator);
    }

    fn deinit(s: *SilentHost) void {
        s.app.deinit();
        s.peer.close(testing.io);
        s.client.deinit();
        s.host.deinit(testing.io);
    }
};

test "link: a late prompt past a fixed deadline does not hold the other replies" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const log_level = quiet_warnings();
    defer testing.log_level = log_level;
    var s: SilentHost = undefined;
    try s.init(2000);
    defer s.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    s.client.deadline = .{ .deadline = .now(testing.io, .awake) };
    _ = try s.client.begin_async(.turn_start, .@"turn/start", .{
        .session = "s_1",
        .input = .{ .text = "hello" },
    }, .{ .tag = "s_1" });
    for (&s.client.async_slots) |*slot| {
        if (slot.active and slot.kind == .turn_start) slot.deadline = s.client.deadline.?;
    }
    const settings = try s.client.begin_async(.settings_read, .@"settings/read", .{
        .session = "s_1",
    }, .{ .tag = "s_1" });
    var writer = s.peer.writer(testing.io, &.{});
    try writer.interface.print(
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"settings\":[]}}}}\n",
        .{settings},
    );
    const handle = s.client.wait_handle() orelse return error.NotConnected;
    _ = try ymir_client.Wake.wait_ready(handle, TIMEOUT_MS);
    _ = try link.drain_async(&s.app, &s.client, arena, .{ .root = "/repo" });
    try testing.expect(!s.client.has_async_tag(.settings_read, "s_1"));
    try testing.expect(s.client.has_async_tag(.turn_start, "s_1"));
    // The wait is a real one: the slot is not at its deadline again at once.
    try testing.expect(s.client.peek_async() == null);
    try testing.expectEqualStrings(link.HOST_SILENT, s.app.composer.notice());
}

test "link: background subagent open stays non-blocking and keeps another session's subscribe" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const log_level = quiet_warnings();
    defer testing.log_level = log_level;
    var s: SilentHost = undefined;
    try s.init(30);
    defer s.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try s.app.set_sessions(&.{
        .{ .id = "s_x", .status = .idle },
        .{ .id = "s_y", .status = .idle },
    });
    try link.open_sidebar(&s.app, &s.client, arena, "s_y");
    // A row of a subagent opens its parent session non-blocking and preserves side.pending.
    s.app.side.pending = try subagent_tabs.RunId.from("run-a");
    s.app.intent = .{ .open = s.app.find_session("s_x") orelse return error.MissingSession };
    try link.perform(&s.app, &s.client, arena, .{ .root = "/repo" });
    try testing.expect(s.client.has_async_tag(.session_subscribe, "s_x"));
    try testing.expect(s.client.has_async_tag(.session_subscribe, "s_y"));
    try testing.expectEqualStrings("run-a", s.app.side.pending.?.get());
    try testing.expectEqualStrings("", s.app.composer.notice());
    // When the subscribe passes its deadline, the notice shows while the session is still opening.
    try testing.io.sleep(.fromMilliseconds(40), .awake);
    _ = try link.drain_async(&s.app, &s.client, arena, .{ .root = "/repo" });
    try testing.expectEqualStrings(link.HOST_SILENT, s.app.composer.notice());
}

test "link: a frame during the decode of an opened session leaves its reply to the decode" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var s: SilentHost = undefined;
    try s.init(TIMEOUT_MS);
    defer s.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const project: link.Project = .{ .root = "/repo" };
    s.client.served.insert(.@"turn/start");
    try s.app.set_sessions(&.{
        .{ .id = "s_a", .status = .idle },
        .{ .id = "s_b", .status = .idle },
    });
    try s.app.set_current("s_a");
    // The prompt of A gets no reply while the user opens B.
    s.app.composer.set_text("waits");
    s.app.ask(.{ .submit = .queue });
    try link.perform(&s.app, &s.client, arena, project);
    try testing.expect(s.client.has_async_tag(.turn_start, "s_a"));
    s.app.ask(.{ .open = s.app.find_session("s_b") orelse return error.MissingSession });
    try link.perform(&s.app, &s.client, arena, project);
    const request = find_async_id(&s.client, .session_subscribe, "s_b") orelse
        return error.NoRequest;
    var writer = s.peer.writer(testing.io, &.{});
    try writer.interface.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"last_seq\":1," ++
        "\"snapshot\":{{\"snapshot_seq\":1,\"session\":{{\"id\":\"s_b\",\"status\":\"idle\"," ++
        "\"last_seq\":1}},\"items\":[]}}}}}}\n", .{request});
    _ = try read_ready(&s.app, &s.client, arena, project);
    try testing.expect(s.app.snapshot_job != null);
    // The rest of that frame, and the next ones, run while the decode has not been taken.
    try link.perform(&s.app, &s.client, arena, project);
    try testing.expect(!try link.drain_async(&s.app, &s.client, arena, project));
    try testing.expect(s.app.snapshot_job != null);
    try testing.expect(s.client.has_async_tag(.session_subscribe, "s_b"));
    try settle_open_in(&s.app, &s.client, arena, project);
    try testing.expectEqualStrings("s_b", s.app.current() orelse "");
    try testing.expect(s.client.has_async_tag(.turn_start, "s_a"));
}

test "link: late subscribes of sessions that nobody shows free their slots" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const log_level = quiet_warnings();
    defer testing.log_level = log_level;
    var s: SilentHost = undefined;
    try s.init(10);
    defer s.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try s.app.set_current("s_0");
    for (0..ymir_client.client.ASYNC_SLOTS_MAX) |i| {
        const id = try arena.print("s_{d}", .{i});
        _ = try s.client.begin_warm_subscribe(.{ .session = id });
    }
    const params: ymir_client.wire.Params(.@"settings/read") = .{ .session = "s_0" };
    try testing.expectError(
        error.Backlog,
        s.client.begin_async(.settings_read, .@"settings/read", params, .{ .tag = "s_0" }),
    );
    try testing.io.sleep(.fromMilliseconds(15), .awake);
    _ = try link.drain_async(&s.app, &s.client, arena, .{ .root = "/repo" });
    // Only the session on the screen still waits, and its wait has a limit too.
    try testing.expect(s.client.has_async_tag(.warm_delta_sync, "s_0"));
    try testing.expect(!s.client.has_async_tag(.warm_delta_sync, "s_1"));
    for (0..link.LATE_EXTENSIONS_MAX) |_| {
        try testing.io.sleep(.fromMilliseconds(15), .awake);
        _ = try link.drain_async(&s.app, &s.client, arena, .{ .root = "/repo" });
    }
    try testing.expect(!s.client.has_async_tag(.warm_delta_sync, "s_0"));
    try testing.expectEqualStrings(link.HOST_GAVE_UP, s.app.composer.notice());
    _ = try s.client.begin_async(.settings_read, .@"settings/read", params, .{ .tag = "s_0" });
}

fn submit_text(
    s: *SilentHost,
    arena: std.mem.Allocator,
    text: []const u8,
    mode: ymir_client.wire.TurnMode,
) !void {
    s.app.composer.set_text(text);
    s.app.ask(.{ .submit = mode });
    try link.perform(&s.app, &s.client, arena, .{ .root = "/repo" });
}

/// The host answers the request `id`; `fields` starts at the result or the error.
fn answer_late(s: *SilentHost, arena: std.mem.Allocator, id: i64, fields: []const u8) !void {
    var writer = s.peer.writer(testing.io, &.{});
    try writer.interface.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},{s}}}\n", .{ id, fields });
    const handle = s.client.wait_handle() orelse return error.NotConnected;
    for (0..OPEN_FRAMES_MAX) |_| {
        _ = try ymir_client.Wake.wait_ready(handle, TIMEOUT_MS);
        _ = try link.drain_async(&s.app, &s.client, arena, .{ .root = "/repo" });
        if (!s.client.has_async_id(.turn_start, id)) return;
    }
    return error.Timeout;
}

const PROMPT_STARTED = "\"result\":{\"item\":\"u_1\",\"queued\":false,\"seq\":1}";
const STEER_QUEUED = "\"result\":{\"item\":\"u_2\",\"queued\":true,\"seq\":2}";
const PROMPT_UNCONFIRMED = "\"error\":{\"code\":-32603,\"message\":\"no answer\"," ++
    "\"data\":{\"kind\":\"internal\"}}";
const PROMPT_REFUSED = "\"error\":{\"code\":-32602,\"message\":\"bad input\"," ++
    "\"data\":{\"kind\":\"invalid_params\"}}";

fn two_sessions(s: *SilentHost) !void {
    s.client.served.insert(.@"turn/start");
    try s.app.set_sessions(&.{
        .{ .id = "s_a", .title = "Session A", .status = .idle },
        .{ .id = "s_b", .title = "Session B", .status = .idle },
    });
    try s.app.set_current("s_a");
}

test "link: a prompt that waits does not refuse the prompt of another session" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const log_level = quiet_warnings();
    defer testing.log_level = log_level;
    var s: SilentHost = undefined;
    try s.init(TIMEOUT_MS);
    defer s.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try two_sessions(&s);

    const first = s.client.next_id;
    try submit_text(&s, arena, "prompt a", .queue);
    try testing.expect(s.app.has_pending_turn_start("s_a"));
    try s.app.set_current("s_b");
    try testing.expect(!s.app.prompt_wait);
    const second = s.client.next_id;
    try submit_text(&s, arena, "prompt b", .queue);
    try testing.expectEqual(second + 1, s.client.next_id);
    try testing.expectEqualStrings("", s.app.composer.text());
    try testing.expect(s.app.has_pending_turn_start("s_a"));
    try testing.expect(s.app.has_pending_turn_start("s_b"));

    // Each session shows its own waiting prompt when it opens again.
    try s.app.set_current("s_a");
    queue_link.show_turn_start(&s.app, arena);
    try testing.expect(s.app.prompt_wait);
    try testing.expectEqual(1, s.app.timeline.row_count());
    try testing.expectEqualStrings("prompt a", s.app.timeline.row(0).body);
    try s.app.set_current("s_b");
    queue_link.show_turn_start(&s.app, arena);
    try testing.expectEqual(1, s.app.timeline.row_count());
    try testing.expectEqualStrings("prompt b", s.app.timeline.row(0).body);

    // The refusal of A keeps the state of B, and A gets its text back.
    try answer_late(&s, arena, first, PROMPT_REFUSED);
    try testing.expect(!s.app.has_pending_turn_start("s_a"));
    try testing.expect(s.app.has_pending_turn_start("s_b"));
    try testing.expect(s.app.prompt_wait);
    try testing.expectEqualStrings("", s.app.composer.text());
    try testing.expectEqual(1, s.app.timeline.row_count());
    try answer_late(&s, arena, second, PROMPT_STARTED);
    try testing.expect(!s.app.prompt_wait);
    try testing.expectEqualStrings("u_1", s.app.timeline.row(0).id);
    try s.app.set_current("s_a");
    try testing.expectEqualStrings("prompt a", s.app.composer.text());
}

/// Opens `session`. The host answers with an idle session, if its view is not already here.
fn open_idle(s: *SilentHost, arena: std.mem.Allocator, session: []const u8) !void {
    const project: link.Project = .{ .root = "/repo" };
    s.app.ask(.{ .open = s.app.find_session(session) orelse return error.MissingSession });
    try link.perform(&s.app, &s.client, arena, project);
    const request = find_async_id(&s.client, .session_subscribe, session) orelse
        return testing.expectEqualStrings(session, s.app.current() orelse "");
    var writer = s.peer.writer(testing.io, &.{});
    try writer.interface.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"last_seq\":1," ++
        "\"snapshot\":{{\"snapshot_seq\":1,\"session\":{{\"id\":\"{s}\",\"status\":\"idle\"," ++
        "\"last_seq\":1}},\"items\":[]}}}}}}\n", .{ request, session });
    try settle_open_in(&s.app, &s.client, arena, project);
}

test "link: the rows behind a refused prompt wait for the user when its session opens again" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const log_level = quiet_warnings();
    defer testing.log_level = log_level;
    for ([_][]const u8{ PROMPT_REFUSED, PROMPT_UNCONFIRMED }, [_][]const u8{
        "The server did not take a prompt in \"Session A\". " ++
            "Open that session: its text is there.",
        "The server did not confirm a prompt in \"Session A\". " ++
            "Open that session and check before you send it again.",
    }) |reply, toast| {
        var s: SilentHost = undefined;
        try s.init(TIMEOUT_MS);
        defer s.deinit();
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        try two_sessions(&s);
        const first = s.client.next_id;
        try submit_text(&s, arena, "one", .queue);
        try submit_text(&s, arena, "two", .queue);
        try open_idle(&s, arena, "s_b");
        try answer_late(&s, arena, first, reply);
        const told = &s.app.toasts.history[s.app.toasts.history_count - 1];
        try testing.expectEqualStrings(toast, told.text());

        try open_idle(&s, arena, "s_a");
        const q = s.app.local_queue() orelse return error.MissingQueue;
        if (q.hold.kind != .none) {
            // The user takes the uncertain text back to the draft.
            s.app.composer.restore(testing.allocator, &q.hold.bytes, &q.hold.continuing);
            q.hold.kind = .none;
        }
        try testing.expectEqualStrings("one", s.app.composer.text());
        try testing.expect(q.due);
        try testing.expectEqualStrings("two", q.text(0));
        try testing.expectEqual(null, q.next_send(false));
        try testing.expectEqual(.draft, q.paused);

        // The next send of the user goes first, and the row goes after its turn.
        const again = s.client.next_id;
        s.app.ask(.{ .submit = .queue });
        try link.perform(&s.app, &s.client, arena, .{ .root = "/repo" });
        try answer_late(&s, arena, again, PROMPT_STARTED);
        try testing.expectEqual(null, q.next_send(false));
        q.due = true;
        try testing.expectEqual(0, q.next_send(false));
    }
}

test "link: a dropped link names the session of a prompt that is not on the screen" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const log_level = quiet_warnings();
    defer testing.log_level = log_level;
    var s: SilentHost = undefined;
    try s.init(TIMEOUT_MS);
    defer s.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try two_sessions(&s);
    try submit_text(&s, arena, "one", .queue);
    try s.app.set_current("s_b");
    // A first prompt can fail before its session has a title.
    try s.app.set_sessions(&.{
        .{ .id = "s_a", .title = "", .status = .idle },
        .{ .id = "s_b", .title = "Session B", .status = .idle },
    });
    queue_link.freeze_turn_starts(&s.app);
    try testing.expectEqual(1, s.app.toasts.history_count);
    try testing.expectEqualStrings(
        "The server did not confirm a prompt in \"New session\". " ++
            "Open that session and check before you send it again.",
        s.app.toasts.history[0].text(),
    );
    const slot = s.app.queues.slot_for("s_a") orelse return error.MissingQueue;
    try testing.expectEqualStrings("one", slot.queue.hold.bytes.items);
}

test "link: Send now of one row does not release the others before the failed prompt" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var s: SilentHost = undefined;
    try s.init(TIMEOUT_MS);
    defer s.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try two_sessions(&s);
    try queue_link.enqueue_text(&s.app, "s_a", "two", .queue);
    try queue_link.enqueue_text(&s.app, "s_a", "three", .queue);
    const q = s.app.local_queue() orelse return error.MissingQueue;
    // The text of the failed prompt is in the draft.
    q.pause(.draft);
    const first = s.client.next_id;
    try queue_link.act(&s.app, &s.client, arena, .{
        .source = .local,
        .key = q.keys[0],
        .kind = .send,
    });
    try testing.expectEqual(first + 1, s.client.next_id);
    try testing.expectEqual(.draft, q.paused);
    q.remove(0, .local);
    try testing.expectEqualStrings("three", q.text(0));
    try testing.expectEqual(null, q.next_send(false));
}

test "link: a saved steer keeps its mode, and a button prompt does not release the rows" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var s: SilentHost = undefined;
    try s.init(TIMEOUT_MS);
    defer s.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try two_sessions(&s);
    try queue_link.enqueue_text(&s.app, "s_a", "two", .queue);
    const q = s.app.local_queue() orelse return error.MissingQueue;
    q.pause(.draft);
    const first = s.client.next_id;
    try queue_link.submit_direct(&s.app, &s.client, arena, "review", .queue);
    try testing.expectEqual(first + 1, s.client.next_id);
    try testing.expectEqual(.draft, q.paused);

    // The user saves a steer while that prompt is in flight: the row goes after it, as a steer.
    const started = try std.json.parseFromSliceLeaky(
        ymir_client.wire.Event,
        arena,
        "{\"session\":\"s_a\",\"type\":\"turn.started\",\"seq\":1," ++
            "\"data\":{\"id\":\"t_1\",\"status\":\"running\"}}",
        .{},
    );
    try testing.expectEqual(.applied, try link.apply(&s.app, arena, .{ .event = started }));
    s.app.composer.begin_edit(testing.allocator, .{ .steer = q.keys[0] }, "two");
    try queue_link.save(&s.app, &s.client, arena);
    try testing.expectEqual(first + 1, s.client.next_id);
    try testing.expectEqual(.steer, q.modes[0]);
}

test "link: a steer that waits for a prompt goes into the turn, before the queued rows" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const log_level = quiet_warnings();
    defer testing.log_level = log_level;
    var s: SilentHost = undefined;
    try s.init(TIMEOUT_MS);
    defer s.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try two_sessions(&s);
    const first = s.client.next_id;
    try submit_text(&s, arena, "one", .queue);
    try submit_text(&s, arena, "two", .queue);
    try submit_text(&s, arena, "three", .steer);
    try submit_text(&s, arena, "four", .steer);
    try s.app.set_current("s_b");
    const q = &(s.app.queues.slot_for("s_a") orelse return error.MissingQueue).queue;
    try testing.expectEqualSlices(
        ymir_client.wire.TurnMode,
        &.{ .queue, .steer, .steer },
        q.modes[0..q.count],
    );
    // The reply comes before the start of the turn: nothing goes between them.
    try answer_late(&s, arena, first, PROMPT_STARTED);
    try link.perform(&s.app, &s.client, arena, .{ .root = "/repo" });
    try testing.expectEqual(first + 1, s.client.next_id);
    s.app.set_status("s_a", .running);
    try link.perform(&s.app, &s.client, arena, .{ .root = "/repo" });
    try testing.expectEqual(first + 2, s.client.next_id);
    try answer_late(&s, arena, first + 1, STEER_QUEUED);
    try testing.expectEqual(2, q.count);

    // A refused steer keeps its row, and does not go again by itself.
    try link.perform(&s.app, &s.client, arena, .{ .root = "/repo" });
    try testing.expectEqual(first + 3, s.client.next_id);
    try answer_late(&s, arena, first + 2, PROMPT_REFUSED);
    try link.perform(&s.app, &s.client, arena, .{ .root = "/repo" });
    try testing.expectEqual(first + 3, s.client.next_id);
    try testing.expectEqualStrings("four", q.text(1));
    try testing.expectEqual(.steer, q.modes[1]);
    // A steer that cannot leave waits too: no new try at each frame.
    q.paused = .none;
    s.client.served.remove(.@"turn/start");
    try link.perform(&s.app, &s.client, arena, .{ .root = "/repo" });
    try testing.expectEqual(first + 3, s.client.next_id);
    try testing.expectEqual(.row, q.paused);
    try expect_prompts(&s, &.{ "one", "three", "four" }, &.{ .queue, .steer, .steer });
}

/// The next requests that the host reads are these prompts, in this order.
fn expect_prompts(
    s: *SilentHost,
    texts: []const []const u8,
    modes: []const ymir_client.wire.TurnMode,
) !void {
    var read_buf: [4096]u8 = undefined;
    var reader = s.peer.reader(testing.io, &read_buf);
    for (texts, modes) |text, mode| {
        const line = try take_request(&reader);
        var buf: [64]u8 = undefined;
        for ([_][]const u8{ "text", "mode" }, [_][]const u8{ text, @tagName(mode) }) |key, value| {
            const member = try std.mem.print(&buf, "\"{s}\":\"{s}\"", .{ key, value });
            try testing.expect(std.mem.find(u8, line, member) != null);
        }
    }
}

test "link: a prompt that waits queues Enter and a steer, and they go once, steer first" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const log_level = quiet_warnings();
    defer testing.log_level = log_level;
    var s: SilentHost = undefined;
    try s.init(TIMEOUT_MS);
    defer s.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try two_sessions(&s);

    const first = s.client.next_id;
    try submit_text(&s, arena, "one", .queue);
    try submit_text(&s, arena, "two", .queue);
    try testing.expectEqualStrings("", s.app.composer.text());
    try submit_text(&s, arena, "three", .steer);
    try testing.expectEqualStrings("", s.app.composer.text());
    try testing.expectEqual(first + 1, s.client.next_id);
    const own = s.app.local_queue() orelse return error.MissingQueue;
    try testing.expectEqual(2, own.count);

    // The end of the turn can come before the reply: the queue does not forget it.
    own.due = true;
    s.app.ask(.{ .queue_action = .{ .source = .local, .key = own.keys[0], .kind = .send } });
    try link.perform(&s.app, &s.client, arena, .{ .root = "/repo" });
    try testing.expect(own.due);
    try testing.expectEqual(first + 1, s.client.next_id);

    // The session keeps its order in the background.
    try s.app.set_current("s_b");
    try link.perform(&s.app, &s.client, arena, .{ .root = "/repo" });
    const slot = s.app.queues.slot_for("s_a") orelse return error.MissingQueue;
    try testing.expect(slot.watching);
    try testing.expectEqual(first + 1, s.client.next_id);
    try answer_late(&s, arena, first, PROMPT_STARTED);
    // No turn runs any more: the steer is the next prompt.
    for (1..3) |sent| {
        slot.queue.due = true;
        const id = s.client.next_id;
        try testing.expectEqual(first + @as(i64, @intCast(sent)), id);
        try link.perform(&s.app, &s.client, arena, .{ .root = "/repo" });
        try testing.expectEqual(id + 1, s.client.next_id);
        try answer_late(&s, arena, id, PROMPT_STARTED);
    }
    try testing.expectEqual(0, slot.queue.count);
    try expect_prompts(&s, &.{ "one", "three", "two" }, &.{ .queue, .queue, .queue });
}

test "link: a prompt that cannot leave stays in the draft with a plain reason" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const log_level = quiet_warnings();
    defer testing.log_level = log_level;
    var s: SilentHost = undefined;
    try s.init(TIMEOUT_MS);
    defer s.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try two_sessions(&s);
    var slots: [ymir_client.client.ASYNC_SLOTS_MAX]i64 = undefined;
    for (&slots) |*id| id.* = try s.client.begin_warm_subscribe(.{ .session = "s_a" });

    try submit_text(&s, arena, "typed text", .queue);
    try testing.expectEqualStrings("typed text", s.app.composer.text());
    try testing.expect(std.mem.find(u8, s.app.composer.notice(), "Backlog") == null);
    try testing.expect(std.mem.find(u8, s.app.composer.notice(), "Your text is kept") != null);
    // Nothing left the app: there is no delivery to check.
    const q = s.app.local_queue() orelse return error.MissingQueue;
    try testing.expectEqual(.none, q.hold.kind);
    try testing.expect(!s.app.has_pending_turn_start("s_a"));

    // A direct prompt has no draft of its own: it goes after the text of the user.
    try s.app.direct_prompt.appendSlice(testing.allocator, "about this diff");
    s.app.ask(.send_prompt);
    try link.perform(&s.app, &s.client, arena, .{ .root = "/repo" });
    try testing.expectEqualStrings("typed text\n\nabout this diff", s.app.composer.text());
    try testing.expectEqualStrings("", s.app.direct_prompt_text());

    s.client.cancel_async_id(slots[0]);
    s.app.ask(.{ .submit = .queue });
    try link.perform(&s.app, &s.client, arena, .{ .root = "/repo" });
    try testing.expectEqualStrings("", s.app.composer.text());
    try testing.expect(s.app.has_pending_turn_start("s_a"));
}

test "link: a prompt that the host refuses goes after the draft that the user typed" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const log_level = quiet_warnings();
    defer testing.log_level = log_level;
    var s: SilentHost = undefined;
    try s.init(TIMEOUT_MS);
    defer s.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try two_sessions(&s);
    const id = s.client.next_id;
    try s.app.direct_prompt.appendSlice(testing.allocator, "about this diff");
    s.app.ask(.send_prompt);
    try link.perform(&s.app, &s.client, arena, .{ .root = "/repo" });
    s.app.composer.set_text("new draft");
    try answer_late(&s, arena, id, PROMPT_REFUSED);
    try testing.expectEqualStrings("new draft\n\nabout this diff", s.app.composer.text());

    // The same for a prompt from the composer.
    const next = s.client.next_id;
    try submit_text(&s, arena, "sent", .queue);
    s.app.composer.set_text("typed after");
    try answer_late(&s, arena, next, PROMPT_REFUSED);
    try testing.expectEqualStrings("typed after\n\nsent", s.app.composer.text());
}

test "link: a side question that cannot open its session stays in the draft" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const log_level = quiet_warnings();
    defer testing.log_level = log_level;
    var s: SilentHost = undefined;
    try s.init(TIMEOUT_MS);
    defer s.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try two_sessions(&s);
    s.client.served.insert(.@"session/fork");
    try s.peer.shutdown(testing.io, .both);
    try testing.expectError(error.Closed, submit_text(&s, arena, "/btw why", .queue));
    try testing.expectEqualStrings("/btw why", s.app.composer.text());
}

test "link: a lost link holds the waiting prompt of each session in that session" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const log_level = quiet_warnings();
    defer testing.log_level = log_level;
    var s: SilentHost = undefined;
    try s.init(TIMEOUT_MS);
    defer s.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try two_sessions(&s);
    try submit_text(&s, arena, "prompt a", .queue);
    try s.app.set_current("s_b");
    try submit_text(&s, arena, "prompt b", .queue);
    // A withdrawal of B was already uncertain: its text stays too.
    const other = s.app.local_queue() orelse return error.MissingQueue;
    other.hold.kind = .cancel;
    other.hold.bytes.clearRetainingCapacity();
    try other.hold.bytes.appendSlice(testing.allocator, "withdrawn b");
    link.freeze_deliveries(&s.app);
    try testing.expect(!s.app.prompt_wait);
    for ([_][]const u8{ "s_a", "s_b" }, [_][]const u8{
        "prompt a",
        "withdrawn b\n\nprompt b",
    }) |session, text| {
        try testing.expect(!s.app.has_pending_turn_start(session));
        const slot = s.app.queues.slot_for(session) orelse return error.MissingQueue;
        try testing.expect(slot.queue.hold.kind != .none);
        try testing.expect(slot.queue.needs_snapshot);
        try testing.expectEqualStrings(text, slot.queue.hold.bytes.items);
    }
}

test "link: refused async submit removes optimistic user message and restores draft" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var host = try FakeHost.init(io);
    defer host.deinit(io);

    var client: Client = try .init(gpa, io, .{ .name = "refuse-async", .timeout_ms = TIMEOUT_MS });
    defer client.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try client.connect(host.path());
    client.served.insert(.@"turn/start");
    var peer = try host.server.accept(io);
    defer peer.close(io);

    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_sessions(&.{.{ .id = "s_ref", .title = "Ref", .status = .idle }});
    try app.set_current("s_ref");

    app.composer.set_text("will be refused");
    app.ask(.{ .submit = .queue });
    try link.perform(&app, &client, arena, .{ .root = "/repo" });
    try testing.expectEqual(@as(u32, 0), app.local_queue().?.count);
    try testing.expectEqual(@as(u32, 1), app.timeline.row_count());
    try testing.expectEqualStrings("will be refused", app.timeline.row(0).body);

    const turn_slot = app.queues.slot_for(app.current().?).?;
    const turn_id = turn_slot.turn_start.?.request_id;
    var writer = peer.writer(io, &.{});
    try writer.interface.writeAll(try std.fmt.allocPrint(
        arena,
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"error\":{{\"code\":-32602," ++
            "\"message\":\"bad input\",\"data\":{{\"kind\":\"invalid_params\"}}}}}}\n",
        .{turn_id},
    ));
    try writer.interface.flush();

    try settle_async_kind(&app, &client, arena, .{ .root = "/repo" }, .turn_start);
    try testing.expectEqual(@as(u32, 0), app.timeline.row_count());
    try testing.expectEqual(@as(u32, 0), app.local_queue().?.count);
    try testing.expectEqualStrings("will be refused", app.composer.text());
}

test "link: mention find_files and find_symbols run async without blocking and cancel stale" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var host = try FakeHost.init(io);
    defer host.deinit(io);

    var client: Client = try .init(gpa, io, .{ .name = "mention-async", .timeout_ms = TIMEOUT_MS });
    defer client.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try client.connect(host.path());
    client.served.insert(.@"x-ymir/files/find");
    client.served.insert(.@"x-ymir/symbols/find");
    var peer = try host.server.accept(io);
    defer peer.close(io);

    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_sessions(&.{.{ .id = "s_m", .title = "Main", .status = .idle }});
    try app.set_current("s_m");

    // 1. Typing `@a` dispatches async files/find and returns immediately without waiting.
    try testing.expect(app.mention.follow("@a", 2));
    app.ask(.find_files);
    try link.perform(&app, &client, arena, .{ .root = "/repo" });
    const first_id = app.mention.inflight_files_id orelse return error.TestUnexpectedResult;
    try testing.expect(client.has_async_id(.files_find, first_id));

    // 2. Typing `@ab` cancels the first request and starts a new one.
    try testing.expect(app.mention.follow("@ab", 3));
    app.ask(.find_files);
    try link.perform(&app, &client, arena, .{ .root = "/repo" });
    const second_id = app.mention.inflight_files_id orelse return error.TestUnexpectedResult;
    try testing.expect(second_id != first_id);
    try testing.expect(!client.has_async_id(.files_find, first_id));
    try testing.expect(client.has_async_id(.files_find, second_id));

    // Stale reply for first_id is ignored; fresh reply for second_id populates mention paths.
    var writer = peer.writer(io, &.{});
    const replies = try std.fmt.allocPrint(
        arena,
        "{{\"jsonrpc\":\"2.0\",\"id\":{d}," ++
            "\"result\":{{\"paths\":[\"old.zig\"],\"backend\":\"builtin\"}}}}\n" ++
            "{{\"jsonrpc\":\"2.0\",\"id\":{d}," ++
            "\"result\":{{\"paths\":[\"src/ab.zig\"],\"backend\":\"builtin\"}}}}\n",
        .{ first_id, second_id },
    );
    try writer.interface.writeAll(replies);
    try writer.interface.flush();
    try settle_async_kind(&app, &client, arena, .{ .root = "/repo" }, .files_find);
    try testing.expectEqual(@as(?i64, null), app.mention.inflight_files_id);
    try testing.expectEqual(@as(u32, 1), app.mention.path_count());
    try testing.expectEqualStrings("src/ab.zig", app.mention.path(0));

    // 3. Switching to `@src/ab.zig:foo` dispatches async symbols/find and settles on drain_async.
    try testing.expect(app.mention.follow("@src/ab.zig:foo", 15));
    app.ask(.find_symbols);
    try link.perform(&app, &client, arena, .{ .root = "/repo" });
    const sym_id = app.mention.inflight_symbols_id orelse return error.TestUnexpectedResult;
    try testing.expect(client.has_async_id(.symbols_find, sym_id));

    const sym_reply = try std.fmt.allocPrint(
        arena,
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"state\":\"ready\",\"bind_path\":false," ++
            "\"symbols\":[{{\"name\":\"foo_fn\",\"path\":\"src/ab.zig\"," ++
            "\"kind\":\"function\",\"line\":42,\"signature\":\"fn foo_fn()\"}}]}}}}\n",
        .{sym_id},
    );
    try writer.interface.writeAll(sym_reply);
    try writer.interface.flush();
    try settle_async_kind(&app, &client, arena, .{ .root = "/repo" }, .symbols_find);
    try testing.expectEqual(@as(?i64, null), app.mention.inflight_symbols_id);
    try testing.expectEqual(@as(?u32, 42), app.mention.symbol_line("src/ab.zig", "foo_fn"));
}
test "link: subagent.updated routes by authoritative sup:<session> parent_id" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    var app: App = .init(testing.allocator);
    defer app.deinit();
    try app.set_sessions(&.{
        .{ .id = "s_1", .title = "Session 1", .status = .idle },
        .{ .id = "s_2", .title = "Session 2", .status = .idle },
    });
    try app.set_current("s_2");

    // Top-level run rooted at sup:s_1 must never appear under active s_2, even if tagged s_2.
    const ev_top = try std.json.parseFromSliceLeaky(
        ymir_client.wire.Event,
        scratch,
        "{\"session\":\"s_2\",\"seq\":1,\"type\":\"subagent.updated\"," ++
            "\"data\":{\"session\":\"yw_1\",\"parent_id\":\"sup:s_1\",\"state\":\"running\"," ++
            "\"name\":\"lane: Fix A\"}}",
        .{},
    );
    try testing.expectEqual(.applied, try link.apply(&app, scratch, .{ .event = ev_top }));
    try testing.expectEqual(@as(u32, 0), app.subagent_count());
    const bg_s1 = app.side.background.range("s_1");
    try testing.expectEqual(@as(u32, 1), bg_s1.count);
    try testing.expectEqualStrings("yw_1", app.side.background.ids[bg_s1.start].get());

    // Nested child of yw_1 (parent_id=yw_1) resolves via background owner to s_1, not s_2.
    const ev_child = try std.json.parseFromSliceLeaky(
        ymir_client.wire.Event,
        scratch,
        "{\"session\":\"s_2\",\"seq\":2,\"type\":\"subagent.updated\"," ++
            "\"data\":{\"session\":\"yw_1_child\",\"parent_id\":\"yw_1\",\"state\":\"running\"," ++
            "\"name\":\"implement · Fix A\"}}",
        .{},
    );
    try testing.expectEqual(.applied, try link.apply(&app, scratch, .{ .event = ev_child }));
    try testing.expectEqual(@as(u32, 0), app.subagent_count());
    try testing.expectEqual(@as(u32, 2), app.side.background.range("s_1").count);
}

test "link: queue retry error notice clears on empty status_line, queue shrink, or turn.started" {
    const gpa = testing.allocator;
    var app = try App.create(gpa);
    defer app.destroy();
    var scratch_state: std.heap.ArenaAllocator = .init(gpa);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();

    const retry_line =
        "the queue waits: the next message did not start (Busy); new attempt in 2 s";
    try app.set_sessions(&.{.{ .id = "s_1", .title = "Session 1", .status = .idle }});
    try app.set_current("s_1");
    const err_ev = try std.json.parseFromSliceLeaky(
        ymir_client.wire.Event,
        scratch,
        "{\"session\":\"s_1\",\"seq\":1,\"type\":\"status.updated\"," ++
            "\"data\":{\"busy\":false,\"status_line\":\"" ++ retry_line ++
            "\",\"x-ymir/level\":\"error\"}}",
        .{},
    );
    _ = try link.apply(app, scratch, .{ .event = err_ev });
    try testing.expect(app.composer.notice().len > 0);
    try testing.expectEqual(.failure, app.composer.notice_level);

    // Case 1: empty status_line clears the queue retry error notice automatically.
    const clear_ev = try std.json.parseFromSliceLeaky(
        ymir_client.wire.Event,
        scratch,
        "{\"session\":\"s_1\",\"seq\":2,\"type\":\"status.updated\"," ++
            "\"data\":{\"busy\":false,\"status_line\":\"\"}}",
        .{},
    );
    _ = try link.apply(app, scratch, .{ .event = clear_ev });
    try testing.expectEqualStrings("", app.composer.notice());

    // Case 1b: empty status_line MUST NOT clear an unrelated notice.
    app.composer.set_notice(.failure, "The server refused the prompt. Your text is kept.", .{});
    const clear_ev2 = try std.json.parseFromSliceLeaky(
        ymir_client.wire.Event,
        scratch,
        "{\"session\":\"s_1\",\"seq\":3,\"type\":\"status.updated\"," ++
            "\"data\":{\"busy\":false,\"status_line\":\"\"}}",
        .{},
    );
    _ = try link.apply(app, scratch, .{ .event = clear_ev2 });
    try testing.expectEqualStrings(
        "The server refused the prompt. Your text is kept.",
        app.composer.notice(),
    );
    app.composer.clear_notice();

    // Case 2: removing the failing message (queue shrinks 2 -> 1) clears queue retry notice.
    try app.pending.load(gpa, &.{
        .{ .id = "q_1", .text = "first", .mode = .queue },
        .{ .id = "q_2", .text = "second", .mode = .queue },
    });
    const err_ev2 = try std.json.parseFromSliceLeaky(
        ymir_client.wire.Event,
        scratch,
        "{\"session\":\"s_1\",\"seq\":4,\"type\":\"status.updated\"," ++
            "\"data\":{\"busy\":false,\"status_line\":\"" ++ retry_line ++
            "\",\"x-ymir/level\":\"error\"}}",
        .{},
    );
    _ = try link.apply(app, scratch, .{ .event = err_ev2 });
    try testing.expect(app.composer.notice().len > 0);
    const q_shrink = try std.json.parseFromSliceLeaky(
        ymir_client.wire.Event,
        scratch,
        "{\"session\":\"s_1\",\"seq\":5,\"type\":\"queue.updated\"," ++
            "\"data\":[{\"id\":\"q_2\",\"text\":\"second\",\"mode\":\"queue\"}]}",
        .{},
    );
    try testing.expectEqual(.applied, try link.apply(app, scratch, .{ .event = q_shrink }));
    try testing.expectEqualStrings("", app.composer.notice());

    // Case 3: turn.started clears a stuck queue retry error notice.
    const err_ev3 = try std.json.parseFromSliceLeaky(
        ymir_client.wire.Event,
        scratch,
        "{\"session\":\"s_1\",\"seq\":6,\"type\":\"status.updated\"," ++
            "\"data\":{\"busy\":false,\"status_line\":\"" ++ retry_line ++
            "\",\"x-ymir/level\":\"error\"}}",
        .{},
    );
    _ = try link.apply(app, scratch, .{ .event = err_ev3 });
    try testing.expect(app.composer.notice().len > 0);
    const turn_ev = try std.json.parseFromSliceLeaky(
        ymir_client.wire.Event,
        scratch,
        "{\"session\":\"s_1\",\"seq\":7,\"type\":\"turn.started\"," ++
            "\"data\":{\"id\":\"t_1\",\"status\":\"running\"}}",
        .{},
    );
    _ = try link.apply(app, scratch, .{ .event = turn_ev });
    try testing.expectEqualStrings("", app.composer.notice());
}
test "link: background subagent click uses non-blocking open and opens subagent on snapshot without queue/list" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var host: FakeHost = try .init(io);
    defer host.deinit(io);
    var client: Client = try .init(gpa, io, .{
        .name = "bg-subagent-open",
        .timeout_ms = TIMEOUT_MS,
    });
    defer client.deinit();
    try client.connect(host.path());
    var peer = try host.server.accept(io);
    defer peer.close(io);
    client.served.insert(.@"session/subscribe");
    client.served.insert(.@"session/unsubscribe");
    client.served.insert(.@"session/read");
    client.served.insert(.@"queue/list");
    client.served.insert(.@"subagents/list");
    client.served.insert(.@"session/items");

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_sessions(&.{
        .{ .id = "s_cur", .status = .idle },
        .{ .id = "s_bg", .status = .idle },
        .{ .id = "s_bg2", .status = .idle },
    });
    try app.set_current("s_cur");

    var rbuf: [4096]u8 = undefined;
    var reader = peer.reader(io, &rbuf);
    var writer = peer.writer(io, &.{});
    const project: link.Project = .{ .root = "/repo" };

    // Case 1: parent snapshot carries the subagent roster -> opens pending subagent non-blocking.
    app.side.pending = try subagent_tabs.RunId.from("yw_sub1");
    app.intent = .{ .open = app.find_session("s_bg") orelse return error.MissingSession };
    // No reply is written yet: perform must return immediately without blocking.
    try link.perform(&app, &client, arena, project);
    try testing.expect(app.opening != null);
    try testing.expectEqualStrings("s_bg", app.opening.?.text());
    try testing.expect(app.side.pending != null);
    try testing.expectEqualStrings("yw_sub1", app.side.pending.?.get());
    try testing.expect(client.has_async_tag(.session_subscribe, "s_bg"));

    const open_req = try reader.interface.takeDelimiterExclusive('\n');
    reader.interface.toss(1);
    try testing.expect(std.mem.find(u8, open_req, "\"method\":\"session/subscribe\"") != null);
    try testing.expect(std.mem.find(u8, open_req, "\"session\":\"s_bg\"") != null);
    try testing.expect(std.mem.find(u8, open_req, "\"queue/list\"") == null);

    try writer.interface.writeAll(
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"last_seq\":2,\"snapshot\":{" ++
            "\"snapshot_seq\":2,\"session\":{\"id\":\"s_bg\",\"title\":\"Bg Parent\"," ++
            "\"status\":\"idle\",\"last_seq\":2},\"items\":[]," ++
            "\"subagents\":[{\"session\":\"yw_sub1\",\"state\":\"running\",\"name\":\"Worker 1\"}]}}}\n",
    );
    try settle_open_in(&app, &client, arena, project);
    try testing.expectEqualStrings("s_bg", app.current().?);
    try testing.expect(app.side.pending == null);
    try testing.expectEqual(@as(?u32, 0), app.active_subagent_tab());
    try testing.expectEqual(app_file.Intent.subagent_read, app.intent);

    // Performing .subagent_read also returns immediately without blocking or sending session/read.
    try link.perform(&app, &client, arena, project);
    try testing.expect(client.has_async_tag(.session_subscribe, "yw_sub1"));

    // Read all requests triggered by finish_open + .subagent_read: must not include queue/list
    // or session/read for yw_sub1.
    var sub_req_id: ?i64 = null;
    for (0..4) |_| {
        const line = try reader.interface.takeDelimiterExclusive('\n');
        reader.interface.toss(1);
        try testing.expect(std.mem.find(u8, line, "\"method\":\"queue/list\"") == null);
        if (std.mem.find(u8, line, "\"yw_sub1\"") != null) {
            try testing.expect(std.mem.find(u8, line, "\"method\":\"session/subscribe\"") != null);
            const id_start = (std.mem.find(u8, line, "\"id\":") orelse return error.MissingId) + 5;
            var id_end = id_start;
            while (id_end < line.len and line[id_end] >= '0' and line[id_end] <= '9') id_end += 1;
            sub_req_id = try std.fmt.parseInt(i64, line[id_start..id_end], 10);
            break;
        }
    }
    const sub_id = sub_req_id orelse return error.MissingSubagentSubscribe;

    try writer.interface.print(
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"last_seq\":1,\"snapshot\":{{" ++
            "\"snapshot_seq\":1,\"session\":{{\"id\":\"yw_sub1\",\"title\":\"Worker 1\"," ++
            "\"status\":\"running\",\"last_seq\":1}}," ++
            "\"settings\":[{{\"key\":\"x-ymir/state\"," ++
            "\"value\":{{\"display_title\":\"Audit locks\"}}}}]," ++
            "\"items\":[{{\"id\":\"a_1\",\"kind\":\"agent_message\",\"status\":\"completed\"," ++
            "\"data\":{{\"text\":\"Done\"}}}}]}}}}}}\n",
        .{sub_id},
    );
    try settle_async_kind(&app, &client, arena, project, .session_subscribe);
    try testing.expectEqual(@import("../pages/chat/subagents/subagent_tabs.zig").Load.ready, app.subagent_load.state);
    try testing.expectEqual(@as(usize, 1), app.subagent_timeline.row_count());
    try testing.expectEqualStrings("Audit locks", app.subagent_tab_label(0));

    // Case 2: parent snapshot has empty subagents -> pending opens once async subagents/list arrives.
    app.side.pending = try subagent_tabs.RunId.from("yw_sub2");
    app.intent = .{ .open = app.find_session("s_bg2") orelse return error.MissingSession };
    try link.perform(&app, &client, arena, project);
    try testing.expectEqualStrings("yw_sub2", app.side.pending.?.get());

    var bg2_req_id: ?i64 = null;
    for (0..4) |_| {
        const line = try reader.interface.takeDelimiterExclusive('\n');
        reader.interface.toss(1);
        if (std.mem.find(u8, line, "\"method\":\"session/subscribe\"") != null and
            std.mem.find(u8, line, "\"session\":\"s_bg2\"") != null)
        {
            const id_start = (std.mem.find(u8, line, "\"id\":") orelse return error.MissingId) + 5;
            var id_end = id_start;
            while (id_end < line.len and line[id_end] >= '0' and line[id_end] <= '9') id_end += 1;
            bg2_req_id = try std.fmt.parseInt(i64, line[id_start..id_end], 10);
            break;
        }
    }
    try writer.interface.print(
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"last_seq\":1,\"snapshot\":{{" ++
            "\"snapshot_seq\":1,\"session\":{{\"id\":\"s_bg2\",\"title\":\"Bg Parent 2\"," ++
            "\"status\":\"idle\",\"last_seq\":1}},\"items\":[],\"subagents\":[]}}}}}}\n",
        .{bg2_req_id.?},
    );
    try settle_open_in(&app, &client, arena, project);
    try testing.expectEqualStrings("s_bg2", app.current().?);
    try testing.expectEqualStrings("yw_sub2", app.side.pending.?.get());

    // Next perform triggers finish_open -> async subagents/list.
    try link.perform(&app, &client, arena, project);
    try testing.expect(client.has_async(.subagents_list));

    var list_req_id: ?i64 = null;
    for (0..16) |_| {
        const line = try reader.interface.takeDelimiterExclusive('\n');
        reader.interface.toss(1);
        if (std.mem.find(u8, line, "\"method\":\"subagents/list\"") != null) {
            const id_start = (std.mem.find(u8, line, "\"id\":") orelse return error.MissingId) + 5;
            var id_end = id_start;
            while (id_end < line.len and line[id_end] >= '0' and line[id_end] <= '9') id_end += 1;
            list_req_id = try std.fmt.parseInt(i64, line[id_start..id_end], 10);
            break;
        }
    }
    try writer.interface.print(
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"subagents\":[" ++
            "{{\"session\":\"yw_sub2\",\"state\":\"done\",\"name\":\"Worker 2\"}}]}}}}\n",
        .{list_req_id.?},
    );
    try settle_async_kind(&app, &client, arena, project, .subagents_list);
    try testing.expect(app.side.pending == null);
    try testing.expectEqual(@as(?u32, 0), app.active_subagent_tab());
    try testing.expectEqual(app_file.Intent.subagent_read, app.intent);
}
test "subagent run: switching away and back restores cache without flicker and resumes polling" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var host: FakeHost = try .init(testing.io);
    defer host.deinit(testing.io);
    var client: Client = try .init(gpa, testing.io, .{
        .name = "subagent-run-cache-poll",
        .timeout_ms = TIMEOUT_MS,
    });
    defer client.deinit();
    try client.connect(host.path());
    const peer = try host.server.accept(testing.io);
    defer peer.close(testing.io);
    var writer = peer.writer(testing.io, &.{});

    // Initial subscribe reply for a run-folder subagent (no settings => polled = true).
    try writer.interface.writeAll(
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"last_seq\":1,\"snapshot\":{" ++
            "\"snapshot_seq\":1,\"session\":{\"id\":\"yw_r\",\"status\":\"idle\",\"last_seq\":1}," ++
            "\"items\":[{\"id\":\"u_1\",\"kind\":\"user_message\",\"status\":\"completed\"," ++
            "\"turn\":\"t1\",\"data\":{\"text\":\"Scan the tree.\"}}," ++
            "{\"id\":\"r_1\",\"kind\":\"reasoning\",\"status\":\"running\",\"turn\":\"t1\"," ++
            "\"data\":{\"text\":\"Plan the scan.\"}}]}}}\n",
    );

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const scratch = arena.allocator();
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_current("root");
    try app.subagents.update(.{ .session = "yw_r", .state = "running" });
    app.open_subagent(0);
    app.toggle_subagent_tab_pin(0);
    try link.perform(&app, &client, scratch, .{ .id = "project" });
    try settle_async_kind(&app, &client, scratch, .{ .id = "project" }, .session_subscribe);
    try testing.expectEqual(@import("../pages/chat/subagents/subagent_tabs.zig").Load.ready, app.subagent_load.state);
    try testing.expect(app.subagent_load.polled);
    try testing.expectEqual(2, app.subagent_timeline.row_count());

    // Switch away to main tab: caches the timeline and resets app.subagent_load (polled = false).
    app.activate_subagent_tab(null);
    try testing.expect(app.subagent_loaded() == null);
    try testing.expect(!app.subagent_load.polled);

    // Switch back to the pinned subagent tab: restores cached timeline as .ready with polled = false.
    app.activate_subagent_tab(0);
    try testing.expectEqual(@import("../pages/chat/subagents/subagent_tabs.zig").Load.ready, app.subagent_load.state);
    try testing.expect(!app.subagent_load.polled);
    try testing.expectEqual(2, app.subagent_timeline.row_count());
    try testing.expectEqual(app_file.Intent.subagent_read, app.intent);

    // Performing .subagent_read keeps cached timeline visible (.ready) and starts async subscribe.
    try link.perform(&app, &client, scratch, .{ .id = "project" });
    try testing.expectEqual(@import("../pages/chat/subagents/subagent_tabs.zig").Load.ready, app.subagent_load.state);
    try testing.expectEqual(2, app.subagent_timeline.row_count());
    try testing.expect(client.has_async_tag(.session_subscribe, "yw_r"));

    // Reply restores polled = true and refreshes timeline without freezing the tab.
    try writer.interface.writeAll(
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"last_seq\":1,\"snapshot\":{" ++
            "\"snapshot_seq\":1,\"session\":{\"id\":\"yw_r\",\"status\":\"idle\",\"last_seq\":1}," ++
            "\"items\":[{\"id\":\"u_1\",\"kind\":\"user_message\",\"status\":\"completed\"," ++
            "\"turn\":\"t1\",\"data\":{\"text\":\"Scan the tree.\"}}," ++
            "{\"id\":\"r_1\",\"kind\":\"reasoning\",\"status\":\"running\",\"turn\":\"t1\"," ++
            "\"data\":{\"text\":\"Plan the scan.\"}}]}}}\n",
    );
    try settle_async_kind(&app, &client, scratch, .{ .id = "project" }, .session_subscribe);
    try testing.expectEqual(@import("../pages/chat/subagents/subagent_tabs.zig").Load.ready, app.subagent_load.state);
    try testing.expect(app.subagent_load.polled);
    try testing.expectEqual(2, app.subagent_timeline.row_count());

    // Live polling resumes on the restored tab and receives new tool events.
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .cells(100, 30));
    defer t.deinit();
    try writer.interface.writeAll(
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"last_seq\":1}}\n" ++
            "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"session\":\"yw_r\",\"seq\":2," ++
            "\"type\":\"item.started\",\"item\":\"c_1\",\"data\":{\"id\":\"c_1\"," ++
            "\"kind\":\"tool_call\",\"status\":\"running\",\"turn\":\"t1\"," ++
            "\"data\":{\"tool\":\"bash\",\"args\":{\"command\":\"ls\"}}}}}\n",
    );
    try poll_subagent(&t, ctx, &app, &client, scratch);
    try testing.expectEqual(1, try drain_events(&app, &client, scratch));
    try testing.expectEqual(3, app.subagent_timeline.row_count());
}
