const std = @import("std");
const ui = @import("ymui");
const App = @import("app.zig").App;
const dock = @import("dock.zig");
const Testing = ui.testing.Testing;
const gpa = std.testing.allocator;

fn box(ctx: *ui.Context, tag: []const u8) !ui.metrics.Rect {
    const id = ctx.find_tag(tag) orelse return error.TagMissing;
    return ctx.box_of(id) orelse error.BoxMissing;
}

// no reference test: git grep -i -E 'dock|split_leaf|layout_save' a0301b53d -- src/gui
// in /Users/vallahor/projects/odin/ymir shows no dock tree (tabs reorder in one strip only).
test "dock frame: the views split below the chat draw under it in the center" {
    var app: App = .init(gpa);
    defer app.deinit();
    const ctx = try ui.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1480, .height = 720 }, 1));
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    const sidebar = try box(ctx, "sidebar_card");
    const wide = try box(ctx, "center_card");
    try app.dock.split(.views, app.dock.find(.chat).leaf, .bottom);
    _ = try t.settle(ctx, &app);
    const chat = try box(ctx, "center_card");
    const views = try box(ctx, "right_card");
    try std.testing.expectEqual(sidebar.width, (try box(ctx, "sidebar_card")).width);
    // The center takes the width the right card left; the two share it, one over the other.
    try std.testing.expect(chat.width > wide.width);
    try std.testing.expectEqual(chat.x, views.x);
    try std.testing.expectEqual(chat.width, views.width);
    try std.testing.expect(views.y > chat.y + chat.height);
    const bottom = views.y + views.height;
    try std.testing.expectApproxEqAbs(wide.y + wide.height, bottom, 1);
}
