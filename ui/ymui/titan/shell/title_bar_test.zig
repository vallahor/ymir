const std = @import("std");
const title = @import("title_bar.zig");
const context = @import("ymui").context;
const element = @import("ymui").element;
const metrics = @import("ymui").metrics;
const Testing = @import("ymui").testing.Testing;
const KeyCode = @import("ymui").event.KeyCode;

const gpa = std.testing.allocator;
const expect = std.testing.expect;
const expect_equal = std.testing.expectEqual;

const Screen = struct {
    controls: title.Controls = .normal,
    disabled: bool = false,
    crumb: ?u32 = null,
    action: title.Action = .none,

    pub fn run(screen: *Screen, ctx: *context.Context) context.Error!void {
        const frame = try title.title_bar_begin(ctx, @src(), .{
            .tag = "title",
            .disabled = screen.disabled,
            .controls = screen.controls,
        });
        {
            try title.title_slot_begin(ctx, @src(), .content, .{ .tag = "content" });
            defer title.title_slot_end(ctx);
            _ = try element.label(ctx, @src(), "App", .{});
            if (try title.breadcrumbs(ctx, @src(), frame, &.{
                .{ .label = "Project", .tag = "project" },
                .{ .label = "Current", .tag = "current", .current = true },
            }, .{})) |index| screen.crumb = index;
        }
        {
            try title.title_slot_begin(ctx, @src(), .status, .{ .tag = "status" });
            defer title.title_slot_end(ctx);
            _ = try element.label(ctx, @src(), "Online", .{});
        }
        const action = try title.title_bar_end(ctx, @src(), frame);
        if (action != .none) screen.action = action;
    }
};

fn box(ctx: *context.Context, tag: []const u8) metrics.Rect {
    return ctx.box_of(ctx.find_tag(tag).?).?;
}

fn key(t: *Testing, ctx: *context.Context, screen: *Screen, code: KeyCode) !void {
    try t.press_key(code, .{});
    _ = try t.settle(ctx, screen);
}

test "ymui title_bar: custom content and status fit with or without controls in both units" {
    for ([_]metrics.Metrics{ .cells(48, 5), .pixels(.{ .width = 400, .height = 120 }, 1) }) |m| {
        const ctx = try context.Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var t: Testing = .init(gpa, m);
        defer t.deinit();
        var screen: Screen = .{};
        _ = try t.settle(ctx, &screen);
        try expect_equal(m.control_height(.large), box(ctx, "title").height);
        const status = box(ctx, "status");
        const content = box(ctx, "content");
        try expect(status.x >= content.x + content.width);
        try expect(std.mem.find(u8, t.recorded(), "\"App\"") != null);
        try expect(std.mem.find(u8, t.recorded(), "\"Current\"") != null);
        try expect(std.mem.find(u8, t.recorded(), "\"Online\"") != null);
        screen.controls = .hidden;
        _ = try t.settle(ctx, &screen);
        try expect(box(ctx, "status").x > status.x);
        try key(&t, ctx, &screen, .tab);
        try expect_equal(ctx.find_tag("project").?, ctx.focus);
        try key(&t, ctx, &screen, .tab);
        try expect_equal(ctx.find_tag("project").?, ctx.focus);
    }
}

test "ymui title_bar: breadcrumbs and window actions report without changing host state" {
    const ctx = try context.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .cells(48, 5));
    defer t.deinit();
    var screen: Screen = .{};
    _ = try t.settle(ctx, &screen);
    try t.click_tag(ctx, "current");
    _ = try t.settle(ctx, &screen);
    try expect_equal(null, screen.crumb);
    try t.click_tag(ctx, "project");
    _ = try t.settle(ctx, &screen);
    try expect_equal(@as(?u32, 0), screen.crumb);
    for ([_]title.Action{ .minimize, .maximize, .close }) |action| {
        try key(&t, ctx, &screen, .tab);
        try key(&t, ctx, &screen, .enter);
        try expect_equal(action, screen.action);
        try expect_equal(.normal, screen.controls);
    }
    screen.disabled = true;
    screen.action = .none;
    screen.crumb = null;
    _ = try t.settle(ctx, &screen);
    try t.click_tag(ctx, "project");
    try key(&t, ctx, &screen, .tab);
    try key(&t, ctx, &screen, .enter);
    try expect_equal(.none, ctx.focus);
    try expect_equal(.none, screen.action);
    try expect_equal(null, screen.crumb);
}
