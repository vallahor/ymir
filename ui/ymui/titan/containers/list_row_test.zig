const std = @import("std");
const context = @import("ymui").context;
const element = @import("ymui").element;
const metrics = @import("ymui").metrics;
const Testing = @import("ymui").testing.Testing;

const gpa = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const modes = [_]metrics.Metrics{ .cells(60, 30), .pixels(.{ .width = 480, .height = 440 }, 1) };
const IconButton = @import("../controls/icon_button.zig");
const ListRow = @import("list_row.zig");

const LONG = "a title that is much longer than the row that has to show it in one single line";

const Screen = struct {
    fired: u32 = 0,
    removed: u32 = 0,

    pub fn run(screen: *Screen, ctx: *context.Context) context.Error!void {
        _ = try element.box_begin(ctx, @src(), .{ .direction = .column, .width = .grow });
        defer element.box_end(ctx);
        const leads = [_]ListRow.Lead{ .{ .icon = .{ .icon = .search } }, .space };
        const titles = [_][]const u8{ "Short", LONG };
        for (leads, titles, 0..) |lead, title, index| {
            const row = try ListRow.begin(ctx, @src(), .{
                .key = .{ .number = index },
                .tag = if (index == 0) "row_0" else "row_1",
                .lead = lead,
                .title = title,
                .detail = "detail",
            });
            if (try IconButton.button(ctx, @src(), .close, .{
                .tag = if (index == 0) "remove_0" else "remove_1",
                .tooltip_text = "Remove",
            })) screen.removed += 1;
            if (try ListRow.end(ctx, row)) screen.fired += 1;
        }
    }
};

test "titan list_row: trailing controls share an edge and keep their click from the row" {
    for (modes) |frame_metrics| {
        const ctx = try context.Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var view: Testing = .init(gpa, frame_metrics);
        defer view.deinit();
        var screen: Screen = .{};
        _ = try view.settle(ctx, &screen);
        const first = ctx.box_of(ctx.find_tag("remove_0").?).?;
        const second = ctx.box_of(ctx.find_tag("remove_1").?).?;
        try std.testing.expectApproxEqAbs(first.x + first.width, second.x + second.width, 1);
        try expect(second.x + second.width <= frame_metrics.size.width);
        try expect(std.mem.find(u8, view.recorded(), LONG) == null);
        try expect(std.mem.find(u8, view.recorded(), "…") != null);
        try view.click_tag(ctx, "remove_1");
        _ = try view.settle(ctx, &screen);
        try expectEqual(1, screen.removed);
        try expectEqual(0, screen.fired);
        try view.click_tag(ctx, "row_0");
        _ = try view.settle(ctx, &screen);
        try expectEqual(1, screen.removed);
        try expectEqual(1, screen.fired);
    }
}
