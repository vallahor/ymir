//! The list of notes, and the open note below it.
const route = @import("../route.zig");
const app = @import("routes.zig").app;
const Services = @import("services.zig");
const titan = @import("../../root.zig");
const List = @This();
const Cx = app.Cx(List);

pub const Data = struct { rows: []const Services.Row };
pub const Depends = struct { revision: u32 };
pub const saved = .{.scroll};

scroll: f32 = 0,

pub fn depends(_: *const List, in: Cx.Inputs) Depends {
    return .{ .revision = in.services.revision };
}

pub fn load(l: Cx.Load) route.LoadError!?Data {
    if (l.begin) l.services.ask_list(l.ticket);
    return .{ .rows = try l.services.take_list(l.ticket, l.arena) orelse return null };
}

pub fn draw(_: *List, cx: *Cx) Cx.Error!void {
    for (cx.data.rows) |row| {
        const id = try cx.ui.make_id(@src(), .{ .number = @backingInt(row.id) });
        const hit = try titan.element.interact(cx.ui, @src(), id, .{});
        if (hit.hovered) cx.nav.prepare(.{ .note = .{ .id = row.id } });
        const title = row.title.slice();
        if (try titan.Button.draw(cx.ui, @src(), title, .{ .interaction = hit }))
            cx.nav.go(.{ .note = .{ .id = row.id } });
    }
    try cx.outlet();
}

/// A note that fails shows here, below the list, which stays. With no `failed` in this file,
/// the one of the window shows in place of the list.
pub fn failed(_: *List, cx: *Cx.Early, failure: app.Failure) Cx.Error!void {
    const text = if (failure.err == error.NotFound) "Not found" else "Cannot load";
    _ = try titan.label(cx.ui, @src(), text, .{});
    if (try titan.Button.draw(cx.ui, @src(), "Try again", .{})) cx.nav.retry();
}
