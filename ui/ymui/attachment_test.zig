const std = @import("std");
const context = @import("context.zig");
const metrics = @import("metrics.zig");
const attachment = @import("attachment.zig");
const Testing = @import("testing.zig").Testing;
const gpa = std.testing.allocator;

const Screen = struct {
    result: *attachment.Result,
    interactive: bool = false,
    disabled: bool = false,
    state: attachment.State = .done,
    variant: attachment.Variant = .chip,

    pub fn run(screen: Screen, ctx: *context.Context) context.Error!void {
        screen.result.* = try attachment.attachment(ctx, @src(), "a.txt", .{
            .tag = "file",
            .size = 1024,
            .state = screen.state,
            .variant = screen.variant,
            .openable = screen.interactive,
            .removable = screen.interactive,
            .retryable = screen.interactive,
            .disabled = screen.disabled,
        });
    }
};

fn geometry(frame_metrics: metrics.Metrics, width: f32, height: f32) !void {
    const ctx = try context.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var setup: Testing = .init(gpa, frame_metrics);
    defer setup.deinit();
    var result: attachment.Result = .{};
    _ = try setup.settle(ctx, Screen{ .result = &result });
    const box = ctx.box_of(ctx.find_tag("file").?).?;
    try std.testing.expectEqual(width, box.width);
    try std.testing.expectEqual(height, box.height);
    try std.testing.expect(std.mem.find(u8, setup.recorded(), "\"1024 B\"") != null);
    try std.testing.expect(std.mem.find(u8, setup.recorded(), "\"▯\"") != null);
    _ = try setup.settle(ctx, Screen{ .result = &result, .state = .{ .uploading = 0.5 } });
    try std.testing.expect(ctx.find_tag("attachment_progress") != null);
}

test "ymui attachment: file, size and progress in cells" {
    try geometry(.cells(48, 12), 10, 4);
}

test "ymui attachment: file, size and progress in pixels" {
    try geometry(.pixels(.{ .width = 320, .height = 200 }, 1), 70, 40);
}

test "ymui attachment: three upload rows share insets and center the size" {
    const logical: metrics.Metrics = .pixels(.{ .width = 320, .height = 200 }, 1);
    for ([_]f32{ 1, 2 }) |density| {
        const ctx = try context.Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var setup: Testing = .init(gpa, logical.with_density(density));
        defer setup.deinit();
        var result: attachment.Result = .{};
        const screen: Screen = .{
            .result = &result,
            .state = .{ .uploading = 0.6 },
            .interactive = true,
            .variant = .card,
        };
        _ = try setup.settle(ctx, screen);
        const frame = try @import("renderer.zig").run_frame(ctx, &setup, screen);
        const card = ctx.box_of(ctx.find_tag("file").?).?;
        const remove = ctx.box_of(ctx.find_tag("attachment_remove").?).?;
        const track = ctx.box_of(ctx.find_tag("attachment_progress").?).?;
        const inset = ctx.metrics.gap(.md);
        try std.testing.expectEqual(inset, remove.y - card.y);
        try std.testing.expectEqual(inset, card.x + card.width - remove.x - remove.width);
        try std.testing.expectEqual(inset, track.x - card.x);
        try std.testing.expectEqual(inset, card.x + card.width - track.x - track.width);
        try std.testing.expectEqual(inset, card.y + card.height - track.y - track.height);
        var media: ?metrics.Rect = null;
        var name: ?metrics.Rect = null;
        var size: ?metrics.Rect = null;
        var unit: ?metrics.Rect = null;
        for (frame.commands) |item| {
            if (item.kind != .text) continue;
            const data = frame.user_data(&item) orelse continue;
            if (data.icon == .file) media = item.box;
            const bytes = frame.bytes(item.kind.text.text);
            if (std.mem.eql(u8, bytes, "a.txt")) name = item.box;
            if (std.mem.eql(u8, bytes, "1024")) size = item.box;
            if (std.mem.eql(u8, bytes, "B")) unit = item.box;
        }
        const glyph = media orelse return error.LabelNotFound;
        const title = name orelse return error.LabelNotFound;
        const amount = size orelse return error.LabelNotFound;
        const measurement = unit orelse return error.LabelNotFound;
        try std.testing.expectEqual(inset, glyph.x - card.x);
        try std.testing.expect(glyph.x + glyph.width < title.x);
        try std.testing.expect(title.x + title.width < remove.x);
        try std.testing.expectApproxEqAbs(remove.center().y, title.center().y, 1);
        try std.testing.expectApproxEqAbs(remove.center().y, glyph.center().y, 1);
        try std.testing.expect(amount.y >= remove.y + remove.height);
        try std.testing.expectApproxEqAbs(amount.center().y, measurement.center().y, 1);
        try std.testing.expect(amount.x + amount.width < measurement.x);
        const left_gap = amount.x - track.x;
        const right_gap = track.x + track.width - measurement.x - measurement.width;
        try std.testing.expectApproxEqAbs(left_gap, right_gap, 1);
        try std.testing.expect(track.y >= amount.y + amount.height + ctx.metrics.gap(.sm));
        try std.testing.expect(track.y >= measurement.y + measurement.height);
    }
}

test "ymui attachment: remove and retry do not also open the card" {
    const ctx = try context.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var setup: Testing = .init(gpa, .cells(48, 12));
    defer setup.deinit();
    var result: attachment.Result = .{};
    var screen: Screen = .{ .result = &result, .state = .failed, .interactive = true };
    _ = try setup.settle(ctx, screen);
    try setup.click_tag(ctx, "attachment_retry");
    _ = try setup.settle(ctx, screen);
    try std.testing.expectEqual(attachment.Result{ .retried = true }, result);
    try setup.click_tag(ctx, "attachment_remove");
    _ = try setup.settle(ctx, screen);
    try std.testing.expectEqual(attachment.Result{ .removed = true }, result);
    try setup.click(.{ .x = 2, .y = 1 });
    _ = try setup.settle(ctx, screen);
    try std.testing.expectEqual(attachment.Result{ .opened = true }, result);
    screen.disabled = true;
    try setup.click_tag(ctx, "attachment_remove");
    _ = try setup.settle(ctx, screen);
    try std.testing.expectEqual(attachment.Result{}, result);
}
