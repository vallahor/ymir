//! The center tab strip shares its height with the other split.
const ymui = @import("ymui");
const Sizes = @import("diff_view.zig").Sizes;

pub fn draw(ctx: *ymui.context.Context, sizes: Sizes) ymui.context.Error!void {
    _ = try ymui.row_begin(ctx, @src(), .{
        .tag = "center_tabs",
        .width = .grow,
        .height = .{ .fixed = sizes.strip },
        .fill = .background,
        .align_y = .center,
        .gap = .sm,
    });
    _ = try ymui.row_begin(ctx, @src(), .{
        .tag = "main_tab",
        .height = .{ .fixed = sizes.tab_height },
        .fill = .surface,
        .radius = .round,
        .align_y = .center,
    });
    _ = try ymui.box_begin(ctx, @src(), .{ .width = .{ .fixed = sizes.tab_pad } });
    ymui.box_end(ctx);
    _ = try ymui.label(ctx, @src(), "Main", .{ .role = .small, .wrap = .none });
    _ = try ymui.box_begin(ctx, @src(), .{ .width = .{ .fixed = sizes.tab_pad } });
    ymui.box_end(ctx);
    ymui.row_end(ctx);
    const icon: ymui.command.Icon = .plus;
    _ = try ymui.label(ctx, @src(), icon.glyph(), .{ .icon = icon, .color = .muted });
    ymui.row_end(ctx);
}
