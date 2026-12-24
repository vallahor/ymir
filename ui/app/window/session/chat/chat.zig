//! The conversation of a session.
const app = @import("../../../routes.zig").app;
const Cx = app.Cx(@This());

pub fn draw(_: *@This(), _: *Cx) Cx.Error!void {}
