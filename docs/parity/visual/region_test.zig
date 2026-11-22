//! Each region receives its own fresh, fully rendered app. Input in one case cannot prime another.
const std = @import("std");
const a = @import("regions/inspect.zig");
const scene = @import("scene.zig");
const gpa = std.testing.allocator;

fn exercise(comptime region: a.Region, comptime density: u8) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var app = a.App.init(gpa);
    defer app.deinit();
    try scene.load(&app, arena.allocator());
    const ctx = try a.Context.create(gpa, .{ .reduce_motion = true });
    defer ctx.destroy(gpa);
    var driver: a.Driver = .{
        .inner = undefined,
        .script = .{ .gpa = gpa },
        .clock_ms = 1000,
        .frame_ms = 0,
    };
    try driver.inner.init(gpa, std.testing.io, .{
        .target = .offscreen,
        .width = if (density == 1) 1920 else 1400,
        .height = if (density == 1) 1080 else 900,
        .density = density,
        .display = .{ .reduce_motion = true },
    });
    defer driver.inner.deinit();
    defer driver.script.deinit();
    _ = try driver.settle(ctx, &app);
    for (ctx.commands.items) |cmd| {
        if (cmd.kind != .text) continue;
        if (std.mem.startsWith(u8, ctx.event_text(cmd.kind.text.text), "Show Work")) {
            try driver.script.click(cmd.box.center());
            _ = try driver.settle(ctx, &app);
            break;
        }
    }
    try std.testing.expectEqual(0, app.composer.text().len);
    try driver.script.click_tag(ctx, "prompt");
    _ = try driver.settle(ctx, &app);
    try driver.script.type_char('/');
    _ = try driver.settle(ctx, &app);
    try std.testing.expectEqualStrings("/", app.composer.text());
    try std.testing.expect(app.focus == .composer and app.menu.cursor == 0);
    try std.testing.expect(a.bounds(ctx, "menu") != null);
    try std.testing.expectEqual(0, app.toasts.count);
    try std.testing.expectEqual(2, app.diff.count);
    try std.testing.expect(app.diff.files[0].open and app.diff.files[1].open);
    var report: a.Report = .{ .region = region };
    if (density == 1) {
        switch (region) {
            .tabs => try @import("regions/tabs.zig").centers(&report, &driver, ctx),
            .diff => {
                const pane = a.bounds(ctx, "diff_toolbar") orelse return error.MissingToolbar;
                try std.testing.expectEqual(540, pane.width);
                var frame = try driver.inner.capture(gpa);
                defer frame.deinit(gpa);
                @import("regions/diff_sizes.zig").inspect(&report, &driver, ctx, frame);
            },
            else => unreachable,
        }
    } else {
        const inspect = switch (region) {
            .tabs => @import("regions/tabs.zig"),
            .bubble => @import("regions/bubble.zig"),
            .work => @import("regions/work.zig"),
            .rich => @import("regions/rich.zig"),
            .sidebar => @import("regions/sidebar.zig"),
            .diff => @import("regions/diff.zig"),
        };
        try inspect.run(&report, &driver, &app, ctx);
    }
    std.debug.print("TOTAL\t{t}\t{d}\t{d}\n", .{ region, report.checked, report.failed });
    try std.testing.expect(report.checked > 0);
    try std.testing.expectEqual(0, report.failed);
}

test "visual regions: tabs reference mask" {
    try @import("regions/tab_pixels.zig").reference_control();
}

test "visual sizes: reference control" {
    try @import("regions/diff_sizes.zig").reference_control();
}

test "visual sizes: 1x tabs" {
    try exercise(.tabs, 1);
}
test "visual sizes: 1x diff" {
    try exercise(.diff, 1);
}

test "visual regions: tabs" {
    try exercise(.tabs, 2);
}
test "visual regions: bubble" {
    try exercise(.bubble, 2);
}
test "visual regions: work" {
    try exercise(.work, 2);
}
test "visual regions: rich" {
    try exercise(.rich, 2);
}
test "visual regions: sidebar" {
    try exercise(.sidebar, 2);
}
test "visual regions: diff" {
    try exercise(.diff, 2);
}
