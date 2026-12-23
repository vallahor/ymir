//! The window with no session open.
const app = @import("../../routes.zig").app;
const Cx = app.Cx(@This());

pub fn draw(_: *@This(), _: *Cx) Cx.Error!void {}
