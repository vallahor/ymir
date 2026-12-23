//! The socket peer controls when a real vcs/diff reply becomes readable.
const std = @import("std");
const testing = std.testing;
const io = testing.io;
const gpa = testing.allocator;
const titan = @import("titan");
const App = @import("../../app.zig").App;
const Client = @import("ymir_client").Client;
const FakeHost = @import("../../services/link_test.zig").FakeHost;
const read_ready = @import("../../services/link_test.zig").read_ready;
const take_request = @import("../../services/link_test.zig").take_request;
const link = @import("../../services/link.zig");
const project: link.Project = .{ .id = "project" };
const reply = "{\"id\":1,\"result\":{\"diff\":\"\",\"files\":[" ++
    "{\"path\":\"late.txt\",\"status\":\"modified\",\"added\":1}]}}\n";

fn gated_reply(peer: std.Io.net.Stream, release: *std.Io.Event) !void {
    try release.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } });
    var writer = peer.writer(io, &.{});
    try writer.interface.writeAll(reply);
}

test "diff pending: input draws within 50 ms while the Git reply takes two seconds" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var host = try FakeHost.init(io);
    defer host.deinit(io);
    var client: Client = try .init(gpa, io, .{ .name = "slow-diff", .timeout_ms = 5000 });
    defer client.deinit();
    try client.connect(host.path());
    const peer = try host.server.accept(io);
    defer peer.close(io);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_current("root");
    app.panel_show();
    try app.diff.load(&.{.{ .path = "prior.txt" }}, "main", "main");
    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var frames: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 1400, .height = 900 }, 1));
    defer frames.deinit();
    app.diff_pending = false;
    _ = try frames.settle(ctx, &app);
    try frames.click_tag(ctx, "prompt");
    _ = try frames.settle(ctx, &app);
    app.intent = .none;
    app.diff_pending = true;
    try frames.write_text("typing");
    var release: std.Io.Event = .unset;
    var future = try io.concurrent(gated_reply, .{ peer, &release });
    defer if (future.cancel(io)) |_| {} else |_| {};
    defer release.set(io);
    const start = std.Io.Timestamp.now(io, .awake);
    try link.perform(&app, &client, arena.allocator(), project);
    _ = try link.read_connected(&app, &client, arena.allocator(), project);
    _ = try titan.renderer.run_frame(ctx, &frames, &app);
    const elapsed = start.untilNow(io, .awake).toMilliseconds();
    try testing.expectEqualStrings("typing", app.composer.text());
    try testing.expect(elapsed < 50);
    try testing.expect(app.diff.loading);
    // The refresh shows in the toolbar only: a row over the files would move them twice.
    try testing.expect(ctx.find_tag("diff_refreshing") == null);
    try testing.expect(std.mem.find(u8, frames.recorded(), "prior.txt") != null);
    release.set(io);
    try future.await(io);
    try testing.expect(try read_ready(&app, &client, arena.allocator(), project));
    try testing.expectEqualStrings("late.txt", app.diff.path(0));
}

test "diff pending: a source or session switch rejects the previous Git reply" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var host = try FakeHost.init(io);
    defer host.deinit(io);
    var client: Client = try .init(gpa, io, .{ .name = "switch-diff" });
    defer client.deinit();
    try client.connect(host.path());
    const peer = try host.server.accept(io);
    defer peer.close(io);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_current("root");
    app.panel_show();
    app.intent = .none;
    var writer = peer.writer(io, &.{});
    // Already readable, but the host pump has not yet run.
    try writer.interface.writeAll(reply);
    try link.perform(&app, &client, arena.allocator(), project);
    app.diff.pick = .all;
    _ = try link.read_connected(&app, &client, arena.allocator(), project);
    try testing.expectEqual(0, app.diff.count);
    app.diff.pick = .changes;
    app.diff_pending = true;
    try link.perform(&app, &client, arena.allocator(), project);
    try testing.expect(app.diff.request != null);
    try app.set_current("other");
    try writer.interface.writeAll("{\"id\":2" ++ reply["{\"id\":1".len..]);
    _ = try link.read_connected(&app, &client, arena.allocator(), project);
    try testing.expectEqual(0, app.diff.count);
    try testing.expect(app.diff.request == null);
}

test "diff pending: clicking Refresh sends a vcs/diff reload request" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var host = try FakeHost.init(io);
    defer host.deinit(io);
    var client: Client = try .init(gpa, io, .{ .name = "click-refresh", .timeout_ms = 5000 });
    defer client.deinit();
    try client.connect(host.path());
    const peer = try host.server.accept(io);
    defer peer.close(io);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_current("root");
    app.panel_show();
    try app.diff.load(&.{.{ .path = "prior.txt" }}, "main", "main");
    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var frames: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 1400, .height = 900 }, 1));
    defer frames.deinit();
    app.diff_pending = false;
    _ = try frames.settle(ctx, &app);
    app.intent = .none;
    try testing.expect(!app.diff_pending);
    try frames.click_tag(ctx, "refresh");
    _ = try titan.renderer.run_frame(ctx, &frames, &app);
    try testing.expect(app.diff_pending);
    try link.perform(&app, &client, arena.allocator(), project);
    var buffer: [4096]u8 = undefined;
    var reader = peer.reader(io, &buffer);
    const request_line = try reader.interface.takeDelimiterExclusive('\n');
    try testing.expect(std.mem.find(u8, request_line, "\"method\":\"vcs/diff\"") != null);
    var writer = peer.writer(io, &.{});
    try writer.interface.writeAll(reply);
    try testing.expect(try read_ready(&app, &client, arena.allocator(), project));
    try testing.expectEqualStrings("late.txt", app.diff.path(0));
}

test "diff pending: agent file edit and turn end re-ask vcs/diff while showing Git diff" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_current("root");
    app.panel_show();
    try app.diff.load(&.{.{ .path = "prior.txt" }}, "main", "main");
    app.diff.pick = .changes;
    app.diff_pending = false;

    const wire = @import("ymir_client").wire;
    const scratch = arena.allocator();
    for ([_][]const u8{ "item.started", "item.completed" }, 1..) |kind, seq| {
        const line = try std.fmt.allocPrint(scratch,
            \\{{"session":"root","seq":{d},"type":"{s}","item":"g","data":{{"id":"g",
            \\"kind":"file_change","status":"completed","data":{{"path":"two.zig","kind":"modify",
            \\"diff":"--- a/two.zig\n+++ b/two.zig\n@@ -1 +1 @@\n-a\n+b"}}}}}}
        , .{ seq, kind });
        const event = try std.json.parseFromSliceLeaky(wire.Event, scratch, line, .{});
        try testing.expectEqual(.applied, try link.apply(&app, scratch, .{ .event = event }));
    }
    try testing.expect(app.diff_pending);

    app.diff_pending = false;
    const turn_done = try std.json.parseFromSliceLeaky(
        wire.Event,
        scratch,
        \\{"session":"root","seq":3,"type":"turn.completed","data":{"status":"completed"}}
    ,
        .{},
    );
    try testing.expectEqual(.applied, try link.apply(&app, scratch, .{ .event = turn_done }));
    try testing.expect(app.diff_pending);
}

const FAILED_READS_MAX = 3;

/// Performs the due read, lets it pass its deadline and draws the frame after it.
fn fail_read(
    app: *App,
    client: *Client,
    arena: std.mem.Allocator,
    ctx: *titan.Context,
    frames: *titan.testing.Testing,
) !void {
    try link.perform(app, client, arena, project);
    for (0..200) |_| {
        if (app.diff.request == null) break;
        try io.sleep(.fromMilliseconds(5), .awake);
        _ = try link.read_connected(app, client, arena, project);
    }
    try testing.expect(app.diff.request == null);
    _ = try frames.settle(ctx, app);
}

test "diff pending: a failed refresh keeps the last diff, and Retry in the page reads again" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const log_level = testing.log_level;
    testing.log_level = .err;
    defer testing.log_level = log_level;
    var host = try FakeHost.init(io);
    defer host.deinit(io);
    var client: Client = try .init(gpa, io, .{ .name = "failed-diff", .timeout_ms = 40 });
    defer client.deinit();
    try client.connect(host.path());
    const peer = try host.server.accept(io);
    defer peer.close(io);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var app: App = .init(gpa);
    defer app.deinit();
    app.composer.notice_policy = .debug;
    try app.set_current("root");
    app.panel_show();
    try app.diff.load(&.{.{ .path = "prior.txt" }}, "main", "main");
    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var frames: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 1400, .height = 900 }, 1));
    defer frames.deinit();
    app.intent = .none;
    app.diff_pending = true;
    try fail_read(&app, &client, arena.allocator(), ctx, &frames);
    try testing.expectEqualStrings("", app.composer.notice());
    try testing.expectEqualStrings("prior.txt", app.diff.path(0));
    try testing.expect(std.mem.find(u8, frames.recorded(), "prior.txt") != null);
    try testing.expect(std.mem.find(u8, frames.recorded(), "Old diff.") != null);
    try testing.expectEqualStrings("request timed out", app.diff.error_text());
    // An event asks again after each failure: the reads stop at the limit.
    for (1..FAILED_READS_MAX + 3) |_| {
        app.intent = .none;
        app.diff_pending = true;
        try fail_read(&app, &client, arena.allocator(), ctx, &frames);
    }
    var buffer: [4096]u8 = undefined;
    var reader = peer.reader(io, &buffer);
    for (1..FAILED_READS_MAX + 1) |id| {
        const line = try take_request(&reader);
        const request = try std.json.parseFromSliceLeaky(
            struct { id: usize, method: []const u8 },
            arena.allocator(),
            line,
            .{ .ignore_unknown_fields = true },
        );
        try testing.expectEqual(id, request.id);
        try testing.expectEqualStrings("vcs/diff", request.method);
    }
    client.config.timeout_ms = 5000;
    app.intent = .none;
    try frames.click_tag(ctx, "diff_retry");
    _ = try titan.renderer.run_frame(ctx, &frames, &app);
    try link.perform(&app, &client, arena.allocator(), project);
    const line = try take_request(&reader);
    try testing.expect(std.mem.find(u8, line, "\"id\":4,") != null);
    var writer = peer.writer(io, &.{});
    try writer.interface.writeAll("{\"id\":4" ++ reply["{\"id\":1".len..]);
    try testing.expect(try read_ready(&app, &client, arena.allocator(), project));
    _ = try frames.settle(ctx, &app);
    try testing.expectEqualStrings("late.txt", app.diff.path(0));
    try testing.expect(ctx.find_tag("diff_retry") == null);
}
