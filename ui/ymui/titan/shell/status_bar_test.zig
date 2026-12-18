const std = @import("std");
const status = @import("status_bar.zig");
const context = @import("ymui").context;
const metrics = @import("ymui").metrics;
const Testing = @import("ymui").testing.Testing;

const gpa = std.testing.allocator;
const expect = std.testing.expect;
const expect_equal = std.testing.expectEqual;

const Screen = struct {
    disabled: bool = false,
    fired: u32 = 0,

    pub fn run(screen: *Screen, ctx: *context.Context) context.Error!void {
        const frame = try status.status_bar_begin(ctx, @src(), .{
            .tag = "status",
            .disabled = screen.disabled,
        });
        defer status.status_bar_end(ctx);
        {
            try status.status_region_begin(ctx, @src(), .left, .{ .tag = "left" });
            defer status.status_region_end(ctx);
            try status.status_label(ctx, @src(), "Online", .{ .tag = "online" });
            try status.status_separator(ctx, @src(), .none);
            try status.status_label(ctx, @src(), "Sync", .{});
        }
        {
            try status.status_region_begin(ctx, @src(), .center, .{ .tag = "center" });
            defer status.status_region_end(ctx);
            try status.status_label(ctx, @src(), "Ready", .{});
        }
        {
            try status.status_region_begin(ctx, @src(), .right, .{ .tag = "right" });
            defer status.status_region_end(ctx);
            if (try status.status_button(ctx, @src(), frame, "Info", .{ .tag = "info" })) {
                screen.fired += 1;
            }
        }
    }
};

fn box(ctx: *context.Context, tag: []const u8) metrics.Rect {
    return ctx.box_of(ctx.find_tag(tag).?).?;
}

test "ymui status_bar: fixed height, centered middle, and aligned edges in both units" {
    for ([_]metrics.Metrics{ .cells(49, 5), .pixels(.{ .width = 400, .height = 120 }, 1) }) |m| {
        const ctx = try context.Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var t: Testing = .init(gpa, m);
        defer t.deinit();
        var screen: Screen = .{};
        _ = try t.settle(ctx, &screen);
        const bar = box(ctx, "status");
        const pad_x: f32 = @floatFromInt(m.space(.sm));
        const pad_y: f32 = @floatFromInt(m.space(.xs));
        try expect_equal(m.line + 2 * pad_y, bar.height);
        try expect_equal(bar.center().x, box(ctx, "center").center().x);
        try expect_equal(bar.x + pad_x, box(ctx, "online").x);
        const info = box(ctx, "info");
        try expect_equal(bar.x + bar.width - pad_x, info.x + info.width);
        try expect_equal(m.control_height(.compact), info.height);
        try expect(std.mem.find(u8, t.recorded(), "\"Ready\"") != null);
        try expect(std.mem.find(u8, t.recorded(), "color=border") != null);
    }
}

test "ymui status_bar: a small button accepts clicks and keys, and skips disabled" {
    const ctx = try context.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .cells(49, 5));
    defer t.deinit();
    var screen: Screen = .{};
    _ = try t.settle(ctx, &screen);
    try t.press_key(.tab, .{});
    _ = try t.settle(ctx, &screen);
    try expect_equal(ctx.find_tag("info").?, ctx.focus);
    try t.press_key(.enter, .{});
    _ = try t.settle(ctx, &screen);
    try expect_equal(1, screen.fired);
    try t.click_tag(ctx, "info");
    _ = try t.settle(ctx, &screen);
    try expect_equal(2, screen.fired);
    screen.disabled = true;
    _ = try t.settle(ctx, &screen);
    try t.click_tag(ctx, "info");
    try t.press_key(.tab, .{});
    _ = try t.settle(ctx, &screen);
    try expect_equal(2, screen.fired);
    try expect_equal(.none, ctx.focus);
}
