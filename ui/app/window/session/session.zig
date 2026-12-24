//! One session: its panels, which stay as they are while another session is open.
const app = @import("../../routes.zig").app;
const PageDock = @import("../PageDock.zig");
const Cx = app.Cx(@This());

pub const Params = struct { session: @import("../../routes.zig").SessionKey };
pub const saved = .{.dock};

dock: PageDock = .{},

pub fn draw(_: *@This(), cx: *Cx) Cx.Error!void {
    try cx.outlet();
}
