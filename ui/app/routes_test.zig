//! The checks of the route tree, for each page of it.
const std = @import("std");
const titan = @import("titan");
const routes = @import("routes.zig");
const app = routes.app;
const testing = std.testing;

fn no_setup(_: *app.Services) void {}

test "routes: each page keeps its state" {
    try testing.expectEqual(4, try titan.route.test_kit.check_pages(
        app,
        testing.allocator,
        no_setup,
    ));
}

test "routes: a session that comes back from the disk has its own dock" {
    var services: app.Services = .{};
    var router: app.Router = try .init(testing.allocator, &services, .{ .home = {} });
    defer router.deinit();
    var key: app.Key(.session) = .{ .session = .{ .id = .{} } };
    try key.session.id.set("s_a");
    router.nav().go(.{ .chat = key });
    router.step();
    const slot = router.find(.session, key) orelse return error.NoSession;
    router.store.pool(.session).slots[slot].page.dock.maxed = true;

    var bytes: std.Io.Writer.Allocating = .init(testing.allocator);
    defer bytes.deinit();
    try router.write_state(&bytes.writer);
    try testing.expectEqualStrings(
        "{\"version\":1,\"route\":{\"chat\":{\"session\":{\"id\":\"s_a\"}}},\"pages\":[" ++
            "{\"page\":\"session\",\"version\":1,\"key\":{\"session\":{\"id\":\"s_a\"}}," ++
            "\"saved\":{\"dock\":{\"maxed\":true}}}]}",
        bytes.written(),
    );
}
test "routes: the route is the session on screen, and a /btw session has the page of its parent" {
    const App = @import("app.zig").App;
    var old: App = .init(testing.allocator);
    defer old.deinit();
    const ctx = try titan.Context.create(testing.allocator, .{});
    defer ctx.destroy(testing.allocator);
    var t: titan.testing.Testing =
        .init(testing.allocator, .pixels(.{ .width = 1400, .height = 900 }, 1));
    defer t.deinit();
    _ = try t.settle(ctx, &old);
    const router = &old.pages.?.router;
    try testing.expect(router.route == .home);

    try old.btw.set("s_a", "s_side");
    const steps = [_]struct { open: []const u8, page: []const u8 }{
        .{ .open = "s_a", .page = "s_a" },
        .{ .open = "s_b", .page = "s_b" },
        .{ .open = "s_side", .page = "s_a" },
    };
    for (steps) |step| {
        try old.set_current(step.open);
        _ = try t.settle(ctx, &old);
        try testing.expectEqualStrings(step.page, router.route.chat.session.id.slice());
    }
    try old.leave_session();
    _ = try t.settle(ctx, &old);
    try testing.expect(router.route == .home);
}
