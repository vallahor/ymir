const std = @import("std");
const context = @import("ymui").context;
const element = @import("ymui").element;
const metrics = @import("ymui").metrics;
const Testing = @import("ymui").testing.Testing;

const gpa = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const modes = [_]metrics.Metrics{ .cells(60, 30), .pixels(.{ .width = 480, .height = 440 }, 1) };
const FindBar = @import("find_bar.zig");
const TextField = @import("text_field.zig");

const Screen = struct {
    bytes: [32]u8 = undefined,
    len: u32 = 0,
    open: bool = true,
    matches: FindBar.Matches = .{},
    changes: u32 = 0,
    actions: std.EnumArray(FindBar.Action, u32) = .initFill(0),

    pub fn run(screen: *Screen, ctx: *context.Context) context.Error!void {
        var query: TextField.TextBuffer = .init(&screen.bytes);
        query.len = screen.len;
        const find = try FindBar.show(ctx, @src(), &query, .{
            .input_tag = "input",
            .count_tag = "count",
            .previous_tag = "previous",
            .next_tag = "next",
            .close_tag = "close",
            .matches = screen.matches,
            .focus = if (screen.open) true else null,
        });
        screen.open = false;
        screen.len = query.len;
        if (find.changed) screen.changes += 1;
        if (find.action != .none) screen.actions.getPtr(find.action).* += 1;
    }
};

test "titan find_bar: keys and buttons give one action each, none with no match" {
    for (modes) |frame_metrics| {
        const ctx = try context.Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var view: Testing = .init(gpa, frame_metrics);
        defer view.deinit();
        var screen: Screen = .{};
        _ = try view.settle(ctx, &screen);
        try expect(ctx.find_tag("count") == null);
        try view.type_char('a');
        _ = try view.settle(ctx, &screen);
        try expectEqual(1, screen.changes);
        try expect(std.mem.find(u8, view.recorded(), "No results") != null);
        try view.press_key(.enter, .{});
        _ = try view.settle(ctx, &screen);
        try view.click_tag(ctx, "next");
        _ = try view.settle(ctx, &screen);
        try expectEqual(0, screen.actions.get(.next));

        screen.matches = .{ .at = 2, .total = 9, .capped = true };
        screen.open = true;
        _ = try view.settle(ctx, &screen);
        try expect(std.mem.find(u8, view.recorded(), "2 of 9+") != null);
        try view.press_key(.enter, .{});
        _ = try view.settle(ctx, &screen);
        try view.press_key(.enter, .{ .shift = true });
        _ = try view.settle(ctx, &screen);
        try expectEqual(1, screen.actions.get(.next));
        try expectEqual(1, screen.actions.get(.previous));
        try view.press_key(.escape, .{});
        _ = try view.settle(ctx, &screen);
        try expectEqual(1, screen.actions.get(.close));
        for ([_][]const u8{ "next", "previous", "close" }) |tag| {
            try view.click_tag(ctx, tag);
            _ = try view.settle(ctx, &screen);
        }
        try expectEqual(2, screen.actions.get(.next));
        try expectEqual(2, screen.actions.get(.previous));
        try expectEqual(2, screen.actions.get(.close));
    }
}
