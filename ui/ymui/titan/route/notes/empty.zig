//! No note is open.
const app = @import("routes.zig").app;
const List = @import("list.zig");
const titan = @import("../../root.zig");
const Cx = app.Cx(@This());

pub const needs = .{List};

pub fn draw(_: *@This(), cx: *Cx) Cx.Error!void {
    const text = if (cx.layout(List).rows.len == 0) "Write a note" else "Select a note";
    _ = try titan.label(cx.ui, @src(), text, .{});
}
