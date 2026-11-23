const std = @import("std");
const context = @import("context.zig");
const metrics = @import("metrics.zig");
const Testing = @import("testing.zig").Testing;

const gpa = std.testing.allocator;
const modes = [_]metrics.Metrics{ .cells(60, 30), .pixels(.{ .width = 480, .height = 440 }, 1) };
const groups = @import("input_group.zig");
const renderer = @import("renderer.zig");
const input = @import("text_input.zig");

const Screen = struct {
    query: input.TextBuffer,
    search: bool = true,
    disabled: bool = false,
    clicks: u32 = 0,
    submits: u32 = 0,

    pub fn run(screen: *Screen, ctx: *context.Context) context.Error!void {
        const options: input.InputOptions = .{ .tag = "entry", .placeholder = "Find" };
        const result = if (screen.search)
            try groups.search_input(ctx, @src(), &screen.query, .{
                .tag = "group",
                .input = options,
                .clear_tag = "clear",
                .disabled = screen.disabled,
            })
        else
            try groups.input_group(ctx, @src(), &screen.query, .{
                .tag = "group",
                .input = options,
                .disabled = screen.disabled,
                .prefix = .{ .text = "$" },
                .suffix = .{ .button = .{ .face = .{ .text = "USD" }, .tag = "addon" } },
            });
        if (result.suffix_fired) screen.clicks += 1;
        if (result.input.submitted) screen.submits += 1;
    }
};

test "ymui input_group: lays out addons and keeps the input and button key paths" {
    for (modes) |frame_metrics| {
        const ctx = try context.Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var view: Testing = .init(gpa, frame_metrics);
        defer view.deinit();
        var bytes: [32]u8 = undefined;
        var screen: Screen = .{ .query = .init(&bytes), .search = false };
        _ = try view.settle(ctx, &screen);
        const group = ctx.box_of(ctx.find_tag("group").?).?;
        const entry = ctx.box_of(ctx.find_tag("entry").?).?;
        const addon = ctx.box_of(ctx.find_tag("addon").?).?;
        try std.testing.expect(entry.x > group.x);
        try std.testing.expectEqual(frame_metrics.gap(.xs), addon.x - entry.x - entry.width);
        try std.testing.expectApproxEqAbs(group.center().y, addon.center().y, 0.5);
        try std.testing.expect(std.mem.find(u8, view.recorded(), "\"$\"") != null);
        try view.press_key(.tab, .{});
        _ = try view.settle(ctx, &screen);
        try std.testing.expectEqual(ctx.find_tag("entry").?, ctx.focus);
        try view.type_char('5');
        try view.press_key(.enter, .{});
        _ = try view.settle(ctx, &screen);
        try std.testing.expectEqualStrings("5", screen.query.text());
        try std.testing.expectEqual(1, screen.submits);
        try view.press_key(.tab, .{});
        _ = try view.settle(ctx, &screen);
        try std.testing.expectEqual(ctx.find_tag("addon").?, ctx.focus);
        try view.press_key(.enter, .{});
        _ = try view.settle(ctx, &screen);
        try view.type_char(' ');
        _ = try view.settle(ctx, &screen);
        try view.click_tag(ctx, "addon");
        _ = try view.settle(ctx, &screen);
        try std.testing.expectEqual(3, screen.clicks);
    }
}

test "ymui input_group: search clears on Escape and button activation only when enabled" {
    for (modes) |frame_metrics| {
        const ctx = try context.Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var view: Testing = .init(gpa, frame_metrics);
        defer view.deinit();
        var bytes: [32]u8 = undefined;
        var screen: Screen = .{ .query = .init(&bytes) };
        try screen.query.set("needle");
        _ = try view.settle(ctx, &screen);
        const clear_id = ctx.find_tag("clear").?;
        const size = frame_metrics.control_height(.compact);
        try std.testing.expectEqual(size, ctx.box_of(clear_id).?.width);
        try std.testing.expect(std.mem.find(u8, view.recorded(), "icon=search") != null);
        try view.press_key(.escape, .{}); // Not focused yet.
        _ = try view.settle(ctx, &screen);
        try std.testing.expectEqualStrings("needle", screen.query.text());
        try view.click_tag(ctx, "entry");
        _ = try view.settle(ctx, &screen);
        try view.press_key(.escape, .{ .ctrl = true });
        _ = try view.settle(ctx, &screen);
        try std.testing.expectEqualStrings("needle", screen.query.text());
        try std.testing.expectEqual(ctx.find_tag("entry").?, ctx.focus);
        try view.press_key(.escape, .{});
        _ = try view.settle(ctx, &screen);
        try std.testing.expectEqualStrings("", screen.query.text());
        try view.press_key(.tab, .{});
        _ = try view.settle(ctx, &screen);
        try std.testing.expect(ctx.focus != clear_id);
        try view.click_tag(ctx, "entry");
        _ = try view.settle(ctx, &screen);
        try view.type_char('a');
        _ = try view.settle(ctx, &screen);
        try view.press_key(.tab, .{});
        _ = try view.settle(ctx, &screen);
        try std.testing.expectEqual(clear_id, ctx.focus);
        try view.press_key(.enter, .{});
        _ = try view.settle(ctx, &screen);
        try std.testing.expectEqualStrings("", screen.query.text());
        try std.testing.expectEqual(ctx.find_tag("entry").?, ctx.focus);
        try view.type_char('b');
        _ = try view.settle(ctx, &screen);
        try view.click_tag(ctx, "clear");
        _ = try view.settle(ctx, &screen);
        try std.testing.expectEqualStrings("", screen.query.text());
        try screen.query.set("keep");
        screen.disabled = true;
        // A disabled text_input with text asks for a refresh even after layout.
        _ = try renderer.run_frame(ctx, &view, &screen);
        try view.click_tag(ctx, "clear");
        try view.press_key(.escape, .{});
        _ = try renderer.run_frame(ctx, &view, &screen);
        try std.testing.expectEqualStrings("keep", screen.query.text());
    }
}
