const std = @import("std");
const ymui = @import("ymui");
const App = @import("app.zig").App;
const testing = std.testing;
const gpa = testing.allocator;

const Screen = struct {
    app: App,
    ctx: *ymui.Context,
    t: ymui.testing.Testing,

    fn init(screen: *Screen) !void {
        screen.app = .init(gpa);
        errdefer screen.app.deinit();
        try screen.app.set_current("s_field");
        screen.app.focus = .composer;
        screen.ctx = try ymui.Context.create(gpa, .{});
        errdefer screen.ctx.destroy(gpa);
        screen.t = .init(gpa, .pixels(.{ .width = 1400, .height = 900 }, 1));
        errdefer screen.t.deinit();
        try screen.settle();
    }

    fn deinit(screen: *Screen) void {
        screen.t.deinit();
        screen.ctx.destroy(gpa);
        screen.app.deinit();
    }

    fn settle(screen: *Screen) !void {
        _ = try screen.t.settle(screen.ctx, &screen.app);
    }

    fn open(screen: *Screen) !void {
        const point = try ymui.testing.Testing.center_of(screen.ctx, "prompt");
        for ([_]ymui.event.ButtonAction{ .press, .release }) |action| {
            try screen.t.push(.{ .mouse = .{
                .button = .right,
                .action = action,
                .position = point,
            } });
        }
        try screen.settle();
        try testing.expect(screen.ctx.find_tag("field_menu") != null);
    }

    fn pick(screen: *Screen, tag: []const u8) !void {
        try screen.t.click_tag(screen.ctx, tag);
        try screen.settle();
    }
};

test "field menu: Copy puts the selected UTF-8 bytes on the renderer clipboard" {
    var screen: Screen = undefined;
    try screen.init();
    defer screen.deinit();
    try screen.t.write_text("Lé界R");
    try screen.t.press_key(.left, .{});
    try screen.t.press_key(.left, .{ .shift = true });
    try screen.t.press_key(.left, .{ .shift = true });
    try screen.settle();
    try screen.open();
    try screen.pick("field_copy");
    try testing.expectEqualSlices(u8, "é界", screen.t.clipboard_text());
    try testing.expectEqualStrings("Lé界R", screen.app.composer.text());
    try testing.expect(screen.ctx.find_tag("field_menu") == null);
    try testing.expectEqual(screen.ctx.find_tag("prompt").?, screen.ctx.focus);
}
