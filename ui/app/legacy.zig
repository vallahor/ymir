//! The bridge from the route tree to the old screens, which need all of `App`. Each use here goes
//! away when its screen becomes a page. It holds no state of a page.
const std = @import("std");
const titan = @import("titan");
const App = @import("app.zig").App;
const Error = @import("app.zig").Error;
const routes = @import("routes.zig");
const Router = routes.app.Router;
const assert = std.debug.assert;

/// The old screens, for a page that must draw one. Nothing in it leads to `App`.
pub const Screens = opaque {
    fn app_of(screens: *Screens) *App {
        return @ptrCast(@alignCast(screens));
    }

    /// The title strip, the dock with all its panels, and the overlays.
    pub fn draw_window(screens: *Screens, ui: *titan.Context) routes.app.Error!void {
        const app = screens.app_of();
        app.draw_window(ui) catch |err| {
            app.pages.?.failure = err;
            return error.NoPlace;
        };
    }
};

/// The route tree of one `App`. It has a stable address: the router points to the services.
pub const Pages = struct {
    services: routes.app.Services,
    router: Router,
    /// The error of the old screens in this frame. The canvas errors are not errors of a page.
    failure: ?Error = null,

    pub fn create(gpa: std.mem.Allocator) std.mem.Allocator.Error!*Pages {
        const pages = try gpa.create(Pages);
        errdefer gpa.destroy(pages);
        pages.* = .{ .services = .{}, .router = undefined };
        pages.router = try .init(gpa, &pages.services, .{ .home = {} });
        return pages;
    }

    pub fn destroy(pages: *Pages, gpa: std.mem.Allocator) void {
        pages.router.deinit();
        gpa.destroy(pages);
    }

    /// One frame: the route of the open session first, then the drawing.
    pub fn run(pages: *Pages, app: *App, ui: *titan.Context) Error!void {
        const next = route_of(app.listed_session());
        if (!std.meta.eql(next, pages.router.route)) pages.router.nav().go(next);
        pages.router.step();
        // Two sessions can be on screen in two frames, and there is a place for 128.
        assert(std.meta.eql(next, pages.router.route));
        pages.services.screens = @ptrCast(app);
        defer pages.services.screens = null;
        pages.failure = null;
        pages.router.draw(ui) catch |err| switch (err) {
            // Only the old screens give it: the tree has no panels yet.
            error.NoPlace => return pages.failure.?,
            else => |rest| return rest,
        };
    }
};

/// The page of the session `id`, or home with no session. A `/btw` session and a subagent tab
/// belong to the page of their root session.
fn route_of(id: ?[]const u8) routes.app.Route {
    var key: routes.SessionId = .{};
    key.set(id orelse return .{ .home = {} }) catch unreachable; // `App` has the same limit.
    return .{ .chat = .{ .session = .{ .id = key } } };
}
