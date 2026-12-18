const std = @import("std");
const toolbar = @import("toolbar.zig");
const Button = @import("../controls/kit_button.zig");
const IconButton = @import("../controls/icon_button.zig");
const context = @import("ymui").context;
const element = @import("ymui").element;
const metrics = @import("ymui").metrics;
const Testing = @import("ymui").testing.Testing;

const gpa = std.testing.allocator;
const expect = std.testing.expect;
const expect_equal = std.testing.expectEqual;

const Screen = struct {
    picked: ?u32 = null,
    count: u32 = 0,
    disabled: bool = false,
    size: metrics.ControlSize = .medium,

    pub fn run(screen: *Screen, ctx: *context.Context) context.Error!void {
        _ = try element.box_begin(ctx, @src(), .{ .width = .grow, .direction = .column });
        defer ctx.close();
        if (try toolbar.toolbar_begin(ctx, @src(), .{
            .tag = "tools",
            .disabled = screen.disabled,
            .size = screen.size,
            .commands = &.{
                .{ .icon = .folder, .label = "Open", .tag = "open" },
                .{ .icon = .copy, .tag = "copy", .disabled = true },
                .{
                    .icon = .refresh,
                    .tag = "reload",
                    .tooltip_text = "Reload",
                    .separator_before = true,
                },
            },
        })) |index| {
            screen.picked = index;
            screen.count += 1;
        }
        toolbar.toolbar_end(ctx);
        _ = try Button.draw(ctx, @src(), "After", .{ .tag = "after" });
    }
};

fn box(ctx: *context.Context, tag: []const u8) metrics.Rect {
    return ctx.box_of(ctx.find_tag(tag).?).?;
}

test "ymui toolbar: grouped geometry and size in cells and pixels" {
    for ([_]metrics.Metrics{ .cells(48, 8), .pixels(.{ .width = 320, .height = 160 }, 1) }) |m| {
        const ctx = try context.Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var t: Testing = .init(gpa, m);
        defer t.deinit();
        var screen: Screen = .{};
        _ = try t.settle(ctx, &screen);
        const open = box(ctx, "open");
        const copy = box(ctx, "copy");
        const reload = box(ctx, "reload");
        try expect_equal(m.control_height(.medium), box(ctx, "tools").height);
        try expect_equal(IconButton.side_of(&m, .medium), reload.height);
        if (m.unit == .pixel) try expect_equal(reload.height, reload.width);
        try expect(reload.x - copy.x - copy.width > copy.x - open.x - open.width);
        try expect(std.mem.find(u8, t.recorded(), "\"Open\"") != null);
        try expect(std.mem.find(u8, t.recorded(), "color=faint") != null);
        screen.size = .large;
        _ = try t.settle(ctx, &screen);
        try expect_equal(m.control_height(.large), box(ctx, "tools").height);
    }
}

test "ymui toolbar: one Tab stop and arrows wrap without firing or stopping on disabled items" {
    const ctx = try context.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 320, .height = 160 }, 1));
    defer t.deinit();
    var screen: Screen = .{};
    _ = try t.settle(ctx, &screen);
    const open = box(ctx, "open");
    try t.press_key(.tab, .{});
    _ = try t.settle(ctx, &screen);
    try expect_equal(ctx.find_tag("tools").?, ctx.focus);
    try expect_equal(open, box(ctx, "open"));
    try expect(std.mem.find(u8, t.recorded(), "color=focus") != null);
    try t.press_key(.right, .{});
    _ = try t.settle(ctx, &screen);
    try expect_equal(0, screen.count);
    try t.press_key(.enter, .{});
    _ = try t.settle(ctx, &screen);
    try expect_equal(@as(?u32, 2), screen.picked);
    try t.press_key(.right, .{});
    try t.push(.{ .key = .{ .code = .codepoint, .codepoint = ' ' } });
    _ = try t.settle(ctx, &screen);
    try expect_equal(@as(?u32, 0), screen.picked);
    try t.press_key(.tab, .{});
    _ = try t.settle(ctx, &screen);
    try expect_equal(ctx.find_tag("after").?, ctx.focus);
    screen.disabled = true;
    try t.press_key(.tab, .{});
    _ = try t.settle(ctx, &screen);
    try expect_equal(ctx.find_tag("after").?, ctx.focus);
}

test "ymui toolbar: pointer activation moves the roving focus but shows no ring" {
    const ctx = try context.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .cells(48, 8));
    defer t.deinit();
    var screen: Screen = .{};
    _ = try t.settle(ctx, &screen);
    try t.click_tag(ctx, "copy");
    _ = try t.settle(ctx, &screen);
    try expect_equal(null, screen.picked);
    try t.click_tag(ctx, "reload");
    _ = try t.settle(ctx, &screen);
    try expect_equal(@as(?u32, 2), screen.picked);
    try expect_equal(ctx.find_tag("tools").?, ctx.focus);
    try expect(std.mem.find(u8, t.recorded(), "underline") == null);
    try t.press_key(.left, .{});
    try t.press_key(.enter, .{});
    _ = try t.settle(ctx, &screen);
    try expect_equal(@as(?u32, 0), screen.picked);
}
