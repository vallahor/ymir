//! Each region receives its own fresh, fully rendered app. Input in one case cannot prime another.
const std = @import("std");
const a = @import("regions/inspect.zig");
const scene = @import("scene.zig");
const gpa = std.testing.allocator;

fn exercise(comptime region: a.Region) !void {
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
        .width = 1400,
        .height = 900,
        .density = 2,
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
    const inspect = switch (region) {
        .tabs => @import("regions/tabs.zig"),
        .bubble => @import("regions/bubble.zig"),
        .work => @import("regions/work.zig"),
        .rich => @import("regions/rich.zig"),
        .sidebar => @import("regions/sidebar.zig"),
        .diff => @import("regions/diff.zig"),
    };
    try inspect.run(&report, &driver, &app, ctx);
    std.debug.print("TOTAL\t{t}\t{d}\t{d}\n", .{ region, report.checked, report.failed });
    try std.testing.expect(report.checked > 0);
    try std.testing.expectEqual(0, report.failed);
}

test "visual regions: tabs reference mask" {
    try @import("regions/tab_pixels.zig").reference_control();
}

test "visual regions: tabs" {
    try exercise(.tabs);
}
test "visual regions: bubble" {
    try exercise(.bubble);
}
test "visual regions: work" {
    try exercise(.work);
}
test "visual regions: rich" {
    try exercise(.rich);
}
test "visual regions: sidebar" {
    try exercise(.sidebar);
}
test "visual regions: diff" {
    try exercise(.diff);
}
