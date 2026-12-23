//! Settings, over the page that is open.
const app = @import("routes.zig").app;
const titan = @import("../../root.zig");
const Cx = app.Cx(@This());

pub const Params = struct { tab: enum { look, keys } };
pub const saved = .{};

search_open: bool = false,

pub fn draw(_: *@This(), cx: *Cx) Cx.Error!void {
    _ = try titan.label(cx.ui, @src(), switch (cx.params.tab) {
        .look => "Look",
        .keys => "Keys",
    }, .{});
    if (try titan.Button.draw(cx.ui, @src(), "Close", .{})) cx.nav.close();
}
