const std = @import("std");
const context = @import("context.zig");
const metrics = @import("metrics.zig");
const Testing = @import("testing.zig").Testing;

const gpa = std.testing.allocator;
const modes = [_]metrics.Metrics{ .cells(60, 30), .pixels(.{ .width = 480, .height = 440 }, 1) };
const empty = @import("empty_state.zig");

const Screen = struct {
    action: ?empty.Action = .{ .label = "Retry", .tag = "retry" },
    disabled: bool = false,
    fired: u32 = 0,

    pub fn run(screen: *Screen, ctx: *context.Context) context.Error!void {
        if (try empty.empty_state(ctx, @src(), "No results", .{
            .tag = "state",
            .description = "Try again.",
            .action = screen.action,
            .disabled = screen.disabled,
        })) screen.fired += 1;
    }
};

test "ymui empty_state: centers the action and does not fire when disabled or absent" {
    for (modes) |frame_metrics| {
        const ctx = try context.Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var view: Testing = .init(gpa, frame_metrics);
        defer view.deinit();
        var screen: Screen = .{};
        _ = try view.settle(ctx, &screen);
        const state = ctx.box_of(ctx.find_tag("state").?).?;
        const action = ctx.box_of(ctx.find_tag("retry").?).?;
        try std.testing.expectEqual(frame_metrics.size.width, state.width);
        try std.testing.expectApproxEqAbs(state.center().x, action.center().x, 0.5);
        try std.testing.expect(action.y > state.y + frame_metrics.gap(.md));
        try std.testing.expect(std.mem.find(u8, view.recorded(), "\"No results\"") != null);
        try std.testing.expect(std.mem.find(u8, view.recorded(), "\"Try again.\"") != null);
        try std.testing.expect(std.mem.find(u8, view.recorded(), "icon=circle_alert") != null);
        try view.press_key(.tab, .{});
        _ = try view.settle(ctx, &screen);
        try std.testing.expectEqual(ctx.find_tag("retry").?, ctx.focus);
        try view.press_key(.enter, .{});
        _ = try view.settle(ctx, &screen);
        try view.type_char(' ');
        _ = try view.settle(ctx, &screen);
        try view.click_tag(ctx, "retry");
        _ = try view.settle(ctx, &screen);
        try std.testing.expectEqual(3, screen.fired);
        screen.disabled = true;
        _ = try view.settle(ctx, &screen);
        try view.click_tag(ctx, "retry");
        _ = try view.settle(ctx, &screen);
        try std.testing.expectEqual(3, screen.fired);
        screen.action = null;
        _ = try view.settle(ctx, &screen);
        try std.testing.expect(ctx.find_tag("retry") == null);
    }
}
