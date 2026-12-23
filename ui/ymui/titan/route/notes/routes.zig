//! The screens of the example app. A new page is one line here.
const route = @import("../route.zig");
const titan = @import("../../root.zig");

pub const app = route.App(
    @import("services.zig"),
    titan.Context,
    .layout(.window, @import("window.zig"), .{ .contexts = 1 }, &.{
        .layout(.list, @import("list.zig"), .{ .contexts = 1 }, &.{
            .page(.empty, @import("empty.zig"), .{ .contexts = 1 }),
            .page(.note, @import("note.zig"), .{ .contexts = 2, .loaded = 2 }),
        }),
        .overlay(.settings, @import("settings.zig"), .{ .contexts = 2 }),
    }),
);
