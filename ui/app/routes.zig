//! The screens of ymir. A new page is one line here.
const std = @import("std");
const titan = @import("titan");
const Services = @import("services/Services.zig");
const route = titan.route;

pub const SessionId = route.Text(@import("ymir_client").client.SESSION_ID_BYTES_MAX);

/// What names a session page.
pub const SessionKey = union(enum) {
    /// The id that the host gave.
    id: SessionId,
};

pub const app = route.App(
    Services,
    titan.Context,
    .layout(.window, @import("window/window.zig"), .{ .contexts = 1, .loaded = 1 }, &.{
        .page(.home, @import("window/home/home.zig"), .{ .contexts = 1, .loaded = 1 }),
        .layout(.session, @import("window/session/session.zig"), .{
            .contexts = 128,
            .saved = 256,
        }, &.{
            .page(.chat, @import("window/session/chat/chat.zig"), .{}),
        }),
    }),
);

comptime {
    std.debug.assert(app.STORE_BYTES <= 32 << 20);
}
