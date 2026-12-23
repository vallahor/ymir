//! The window: the frame of all pages, and the last place for an error.
const app = @import("routes.zig").app;
const titan = @import("../../root.zig");
const Cx = app.Cx(@This());

pub fn draw(_: *@This(), cx: *Cx) Cx.Error!void {
    _ = try titan.box_begin(cx.ui, @src(), .{ .direction = .column, .width = .grow });
    defer titan.box_end(cx.ui);
    if (try titan.Button.draw(cx.ui, @src(), "Settings", .{}))
        cx.nav.open(.{ .settings = .{ .tab = .look } });
    if (try titan.Button.draw(cx.ui, @src(), "Back", .{})) cx.nav.back();
    try cx.outlet();
}

pub fn loading(_: *@This(), cx: *Cx.Early) Cx.Error!void {
    _ = try titan.label(cx.ui, @src(), "Loading", .{});
}

pub fn failed(_: *@This(), cx: *Cx.Early, failure: app.Failure) Cx.Error!void {
    _ = try titan.label(cx.ui, @src(), @errorName(failure.err), .{});
}
