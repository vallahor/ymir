const std = @import("std");
const IconButton = @import("../controls/icon_button.zig");
const side = @import("sidebar.zig");
const context = @import("ymui").context;
const element = @import("ymui").element;
const metrics = @import("ymui").metrics;
const Testing = @import("ymui").testing.Testing;

const gpa = std.testing.allocator;
const expect = std.testing.expect;
const expect_equal = std.testing.expectEqual;

const Screen = struct {
    active: u8 = 0,
    added: bool = false,
    collapsed: bool = false,
    disabled: bool = false,
    side: side.Side = .left,

    pub fn run(screen: *Screen, ctx: *context.Context) context.Error!void {
        _ = try element.box_begin(ctx, @src(), .{ .width = .grow, .height = .grow });
        defer ctx.close();
        if (screen.side == .right) try main_content(ctx);
        try screen.panel(ctx);
        if (screen.side == .left) try main_content(ctx);
    }

    fn panel(screen: *Screen, ctx: *context.Context) context.Error!void {
        const frame = try side.sidebar_begin(ctx, @src(), .{
            .tag = "nav",
            .collapsed = screen.collapsed,
            .side = screen.side,
            .disabled = screen.disabled,
        });
        defer side.sidebar_end(ctx);
        {
            try side.sidebar_group_begin(ctx, @src(), "Projects", .{});
            defer side.sidebar_group_end(ctx);
            {
                try side.sidebar_header_begin(ctx, @src(), frame, "Projects", .{});
                defer side.sidebar_header_end(ctx);
                if (try IconButton.button(ctx, @src(), .plus, .{
                    .tag = "add",
                    .disabled = frame.disabled,
                })) screen.added = true;
            }
            const root = try side.sidebar_item(ctx, @src(), frame, "Workspace", .{
                .tag = "workspace",
                .icon = .folder,
                .active = screen.active == 0,
            });
            const child = try side.sidebar_item(ctx, @src(), frame, "Tasks", .{
                .tag = "tasks",
                .icon = .file,
                .depth = 1,
                .active = screen.active == 1,
                .badge = "3",
            });
            if (root.fired or child.fired) {
                screen.active = if (child.fired) 1 else 0;
                ctx.refresh(@src());
            }
        }
        try side.sidebar_footer_begin(ctx, @src(), frame, .{ .tag = "footer" });
        defer side.sidebar_footer_end(ctx);
        _ = try IconButton.button(ctx, @src(), .settings, .{ .disabled = frame.disabled });
    }
};

fn main_content(ctx: *context.Context) context.Error!void {
    _ = try element.box_begin(ctx, @src(), .{ .width = .grow, .height = .grow });
    ctx.close();
}

fn box(ctx: *context.Context, tag: []const u8) metrics.Rect {
    return ctx.box_of(ctx.find_tag(tag).?).?;
}

fn recorded(t: *Testing, text: []const u8) bool {
    return std.mem.find(u8, t.recorded(), text) != null;
}

test "ymui sidebar: groups, footer, badge and icon rail record in both units" {
    for ([_]metrics.Metrics{ .cells(48, 14), .pixels(.{ .width = 440, .height = 260 }, 1) }) |m| {
        const ctx = try context.Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var t: Testing = .init(gpa, m);
        defer t.deinit();
        var screen: Screen = .{};
        _ = try t.settle(ctx, &screen);
        const left = box(ctx, "nav");
        try expect_equal(0, left.x);
        try expect_equal(m.control_height(.medium), box(ctx, "tasks").height);
        try expect(box(ctx, "footer").y > box(ctx, "tasks").y + box(ctx, "tasks").height);
        try expect(recorded(&t, "\"Workspace\""));
        try expect(recorded(&t, "\"Tasks\""));
        try expect(recorded(&t, "\"3\""));
        try expect(recorded(&t, "color=selection"));
        screen.side = .right;
        screen.collapsed = true;
        _ = try t.settle(ctx, &screen);
        const right = box(ctx, "nav");
        try expect_equal(m.size.width, right.x + right.width);
        try expect(right.width < left.width);
        try expect(!recorded(&t, "\"Tasks\""));
        // The accent fill is 2.95:1 on the selected row of Targino.
        try expect(recorded(&t, "color=accent_text \"•\""));
    }
}

test "ymui sidebar: header and nested item fire, but disabled navigation does not" {
    const ctx = try context.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .cells(48, 14));
    defer t.deinit();
    var screen: Screen = .{};
    _ = try t.settle(ctx, &screen);
    try t.press_key(.tab, .{});
    try t.press_key(.tab, .{});
    try t.press_key(.tab, .{});
    _ = try t.settle(ctx, &screen);
    try expect_equal(ctx.find_tag("tasks").?, ctx.focus);
    try t.press_key(.enter, .{});
    _ = try t.settle(ctx, &screen);
    try expect_equal(1, screen.active);
    try t.click_tag(ctx, "add");
    _ = try t.settle(ctx, &screen);
    try expect(screen.added);
    screen.disabled = true;
    screen.added = false;
    _ = try t.settle(ctx, &screen);
    try t.click_tag(ctx, "workspace");
    try t.click_tag(ctx, "add");
    try t.press_key(.tab, .{});
    _ = try t.settle(ctx, &screen);
    try expect_equal(1, screen.active);
    try expect(!screen.added);
    try expect_equal(.none, ctx.focus);
}

test "ymui sidebar: reject a depth above the limit before declaring the item" {
    const ctx = try context.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    const result = side.sidebar_item(ctx, @src(), .{
        .collapsed = false,
        .disabled = false,
        .tab_index = 0,
    }, "Too deep", .{ .icon = .file, .depth = side.DEPTH_MAX + 1 });
    try std.testing.expectError(error.TooDeep, result);
}
