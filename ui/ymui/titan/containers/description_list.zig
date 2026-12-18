//! Key-value rows. A value may have its own copy button.

const std = @import("std");
const Clipboard = @import("../controls/clipboard.zig");
const context = @import("ymui").context;
const element = @import("ymui").element;
const Key = @import("ymui").id.Key;

pub const ROWS_MAX = 64;

pub const Layout = enum(u8) { horizontal, stacked };

pub const Row = struct {
    label: []const u8,
    value: []const u8,
    copy: ?Copy = null,

    pub const Copy = struct {
        tag: []const u8 = "",
        accessible_label: []const u8 = "Copy value",
    };
};

pub const Options = struct {
    key: Key = .none,
    tag: []const u8 = "",
    disabled: bool = false,
    tab_index: u16 = 0,
    layout: Layout = .horizontal,
    /// Common horizontal label width in the frame's unit. Null fits the widest label.
    label_width: ?f32 = null,
};

pub fn description_list(
    ctx: *context.Context,
    src: std.lang.SourceLocation,
    rows: []const Row,
    options: Options,
) context.Error!void {
    std.debug.assert(rows.len <= ROWS_MAX);
    _ = try element.box_begin(ctx, src, .{
        .key = options.key,
        .tag = options.tag,
        .semantic = .group,
        .direction = .column,
        .width = .grow,
        .gap = .sm,
    });
    defer ctx.close();
    var label_width: element.Sizing = .fit;
    if (options.layout == .horizontal) {
        const width = options.label_width orelse label_measure(ctx, rows);
        std.debug.assert(std.math.isFinite(width) and width >= 0);
        label_width = .{ .fixed = width };
    }
    for (rows, 0..) |row, index| try draw_row(ctx, row, index, options, label_width);
}

fn label_measure(ctx: *const context.Context, rows: []const Row) f32 {
    std.debug.assert(rows.len <= ROWS_MAX);
    var width: f32 = 0;
    for (rows) |row| width = @max(width, ctx.text_size(.small, row.label).width);
    return width;
}

fn draw_row(
    ctx: *context.Context,
    row: Row,
    index: usize,
    options: Options,
    label_width: element.Sizing,
) context.Error!void {
    _ = try element.box_begin(ctx, @src(), .{
        .key = .{ .number = index },
        .semantic = .group,
        .direction = if (options.layout == .horizontal) .row else .column,
        .width = .grow,
        .gap = if (options.layout == .horizontal) .md else .xs,
    });
    defer ctx.close();
    _ = try element.box_begin(ctx, @src(), .{ .width = label_width });
    try draw_label(ctx, row.label);
    _ = try element.box_begin(ctx, @src(), .{ .width = .grow, .gap = .xs, .align_y = .center });
    defer ctx.close();
    _ = try element.label(ctx, @src(), row.value, .{});
    if (row.copy) |copy| {
        _ = try Clipboard.draw(ctx, @src(), row.value, .{
            .tag = copy.tag,
            .label = copy.accessible_label,
            .disabled = options.disabled,
            .tab_index = options.tab_index,
        });
    }
}

fn draw_label(ctx: *context.Context, label: []const u8) context.Error!void {
    defer ctx.close();
    _ = try element.label(ctx, @src(), label, .{ .role = .small, .color = .muted });
}
