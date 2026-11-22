//! The app against a fake host that answers errors: a failed call shows as a notice and the
//! app goes on; only a lost link is an error of `link.perform`.

const std = @import("std");
const builtin = @import("builtin");
const ymui = @import("ymui");
const ymir_client = @import("ymir_client");
const app_file = @import("app.zig");
const link = @import("link.zig");

const testing = std.testing;
const Client = ymir_client.Client;
const Testing = ymui.testing.Testing;
const Context = ymui.Context;
const App = app_file.App;

const TIMEOUT_MS: u32 = 10_000;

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

/// A unix socket at a short random path in /tmp, for a fake host.
const FakeHost = struct {
    path_buffer: [64]u8,
    path_len: u8,
    server: std.Io.net.Server,

    fn init(io: std.Io) !FakeHost {
        var random: [4]u8 = undefined;
        io.random(&random);
        var host: FakeHost = undefined;
        const name_suffix = std.mem.readInt(u32, &random, .little);
        const name = try std.mem.print(&host.path_buffer, "/tmp/ya_link_{x:0>8}", .{name_suffix});
        host.path_len = @intCast(name.len);
        const address: std.Io.net.UnixAddress = try .init(name);
        host.server = try address.listen(io, .{});
        return host;
    }

    fn path(host: *const FakeHost) []const u8 {
        return host.path_buffer[0..host.path_len];
    }

    fn deinit(host: *FakeHost, io: std.Io) void {
        host.server.deinit(io);
        std.Io.Dir.cwd().deleteFile(io, host.path()) catch |err|
            std.log.warn("link test: {s} stays: {t}", .{ host.path(), err });
    }
};

test "link: an error reply to project/sessions and to session/create is a notice; the app goes on" {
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

test "link: a host that does not list project/sessions or settings/read gets neither; a new session is listed" {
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
