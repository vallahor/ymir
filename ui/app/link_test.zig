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

test "link: an error reply to project/sessions and to session/create is a notice; the app goes on" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var random: [4]u8 = undefined;
    io.random(&random);
    var path_buffer: [64]u8 = undefined;
    const path = try std.mem.print(&path_buffer, "/tmp/ya_link_{x:0>8}", .{std.mem.readInt(u32, &random, .little)});
    const address: std.Io.net.UnixAddress = try .init(path);
    var server = try address.listen(io, .{});
    defer server.deinit(io);
    defer std.Io.Dir.cwd().deleteFile(io, path) catch |err| std.log.warn("link test: {s} stays: {t}", .{ path, err });

    var client: Client = try .init(gpa, io, .{ .name = "link-test", .timeout_ms = TIMEOUT_MS });
    defer client.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try client.connect(path);
    var peer = try server.accept(io);
    var peer_open = true;
    defer if (peer_open) peer.close(io);
    // The replies to the first two requests wait in the socket before the client asks: a host
    // that does not serve project/sessions, and a session that another process writes.
    const replies = "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32601,\"message\":\"project/sessions\"," ++
        "\"data\":{\"kind\":\"method_not_found\"}}}\n" ++
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"error\":{\"code\":-32000,\"message\":\"session s_1 is busy\"," ++
        "\"data\":{\"kind\":\"busy\"}}}\n";
    var writer = peer.writer(io, &.{});
    try writer.interface.writeAll(replies);

    var app: App = .init(gpa);
    defer app.deinit();
    try link.start_sessions(&app, &client, arena, "p_1");
    try testing.expectEqual(0, app.session_count());
    try testing.expectEqualStrings("project/sessions failed: project/sessions", app.composer.notice());

    // The screen starts and shows the notice.
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .cells(100, 16));
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    try testing.expect(std.mem.find(u8, t.recorded(), "project/sessions failed: project/sessions") != null);

    // A user action whose call fails: a notice, no error.
    app.intent = .create;
    try link.perform(&app, &client, arena, "p_1");
    try testing.expectEqualStrings("session/create failed: session s_1 is busy", app.composer.notice());
    _ = try t.settle(ctx, &app);
    try testing.expect(std.mem.find(u8, t.recorded(), "session/create failed: session s_1 is busy") != null);

    // A lost link is the one error: the loop's relink follows.
    peer.close(io);
    peer_open = false;
    app.intent = .create;
    const lost = link.perform(&app, &client, arena, "p_1");
    try testing.expect(lost == error.Closed or lost == error.NotConnected);
}
