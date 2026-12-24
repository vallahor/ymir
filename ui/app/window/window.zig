//! The window: the frame of all pages, and the last place for an error.
const titan = @import("titan");
const app = @import("../routes.zig").app;
const Cx = app.Cx(@This());

pub fn draw(_: *@This(), cx: *Cx) Cx.Error!void {
    if (cx.services.screens) |screens| try screens.draw_window(cx.ui);
    try cx.outlet();
}

pub fn loading(_: *@This(), cx: *Cx.Early) Cx.Error!void {
    _ = try titan.label(cx.ui, @src(), "Loading", .{});
}

pub fn failed(_: *@This(), cx: *Cx.Early, failure: app.Failure) Cx.Error!void {
    _ = try titan.label(cx.ui, @src(), @errorName(failure.err), .{});
}
