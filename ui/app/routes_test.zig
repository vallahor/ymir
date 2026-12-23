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
