const std = @import("std");
const context = @import("context.zig");
const metrics = @import("metrics.zig");
const Testing = @import("testing.zig").Testing;

const gpa = std.testing.allocator;
const modes = [_]metrics.Metrics{ .cells(60, 30), .pixels(.{ .width = 480, .height = 440 }, 1) };
const EmptyState = @import("kit/empty_state.zig");

const Screen = struct {
    action: bool = true,
    disabled: bool = false,
    fired: u32 = 0,

    pub fn run(screen: *Screen, ctx: *context.Context) context.Error!void {
        var state = EmptyState.new("No results").tag("state").description("Try again.");
        if (screen.action) state = state.action("Retry").action_tag("retry");
        if (try state.disabled(screen.disabled).show(ctx, @src())) screen.fired += 1;
    }
};

// no reference test: git grep -n -i 'empty_state' a0301b53d -- 'src/*.odin' finds no empty
// state widget; the boxes and the action rules come from the ymui widget this replaces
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
        screen.action = false;
        _ = try view.settle(ctx, &screen);
        try std.testing.expect(ctx.find_tag("retry") == null);
    }
}

test "ymui empty_state: compact variant left-aligns, omits default icon, and fires action" {
    const CompactScreen = struct {
        with_icon: bool = false,
        fired: u32 = 0,

        pub fn run(screen: *@This(), ctx: *context.Context) context.Error!void {
            var state = EmptyState.new("No subagents")
                .variant(.compact)
                .tag("compact_state")
                .description("Start a subagent from chat.")
                .action("Refresh")
                .action_tag("compact_action");
            if (screen.with_icon) state = state.icon(.search);
            if (try state.show(ctx, @src())) screen.fired += 1;
        }
    };
    for (modes) |frame_metrics| {
        const ctx = try context.Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var view: Testing = .init(gpa, frame_metrics);
        defer view.deinit();
        var screen: CompactScreen = .{};
        _ = try view.settle(ctx, &screen);
        const state = ctx.box_of(ctx.find_tag("compact_state").?).?;
        const action = ctx.box_of(ctx.find_tag("compact_action").?).?;
        try std.testing.expectEqual(frame_metrics.size.width, state.width);
        try std.testing.expectApproxEqAbs(state.x + frame_metrics.gap(.sm), action.x, 0.5);
        try std.testing.expect(std.mem.find(u8, view.recorded(), "\"No subagents\"") != null);
        try std.testing.expect(std.mem.find(u8, view.recorded(), "icon=") == null);
        try view.click_tag(ctx, "compact_action");
        _ = try view.settle(ctx, &screen);
        try std.testing.expectEqual(1, screen.fired);

        screen.with_icon = true;
        _ = try view.settle(ctx, &screen);
        try std.testing.expect(std.mem.find(u8, view.recorded(), "icon=search") != null);
    }
}
