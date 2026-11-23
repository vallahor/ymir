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

    pub fn run(screen: Screen, ctx: *context.Context) context.Error!void {
        screen.result.* = try attachment.attachment(ctx, @src(), "a.txt", .{
            .tag = "file",
            .size = 1024,
            .state = screen.state,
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
