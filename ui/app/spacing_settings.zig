//! Edit the local layout values in Appearance.
const std = @import("std");
const ymui = @import("ymui");
const controls = @import("settings_controls.zig");
const Spacing = @import("spacing.zig");
const Context = ymui.Context;
const Error = ymui.context.Error;

const Range = struct { default: i32, min: i32, max: i32 };
const STEPPER_WIDTH = 136;

pub fn draw(ctx: *Context, spacing: *Spacing, code_font: *i32) Error!void {
    try number_row(ctx, @src(), .none, "Code font size", "pt", code_font, .{
        .default = Spacing.CODE_FONT_DEFAULT,
        .min = Spacing.CODE_FONT_MIN,
        .max = Spacing.CODE_FONT_MAX,
    });
    try scale_row(ctx, &spacing.scale);
    const titles: std.EnumArray(Spacing.Gap, []const u8) = .init(.{
        .message = "Above a sent message",
        .footer = "Under a sent message",
        .reply = "Under a reply",
        .run = "After a run of tools",
        .tool_row = "Between tool rows",
        .notice = "Under a notice line",
        .queue = "Between waiting steers",
    });
    for (std.enums.values(Spacing.Gap)) |gap| {
        var value = spacing.value(gap);
        const key: ymui.id.Key = .{ .number = @backingInt(gap) };
        try number_row(ctx, @src(), key, titles.get(gap), "px", &value, .{
            .default = Spacing.DEFAULT.value(gap),
            .min = 0,
            .max = Spacing.GAP_MAX,
        });
        spacing.set(gap, value);
    }
    try number_row(ctx, @src(), .none, "Sidebar worker rows", "px", &spacing.worker_row, .{
        .default = Spacing.DEFAULT.worker_row,
        .min = Spacing.WORKER_ROW_MIN,
        .max = Spacing.WORKER_ROW_MAX,
    });
}

fn scale_row(ctx: *Context, value: *i32) Error!void {
    const initial = value.*;
    const row = try controls.settings_row_begin(ctx, @src(), .{
        .title = "Spacing",
        .description = "Scale all vertical gaps in the chat. Set each gap below.",
        .dirty = initial != Spacing.DEFAULT.scale,
        .control_below = true,
    });
    defer controls.settings_row_end(ctx);
    if (row.reset) value.* = Spacing.DEFAULT.scale;
    _ = try ymui.slider_int(ctx, @src(), value, .{
        .tag = "spacing_scale",
        .accessible_label = "Spacing",
        .min = Spacing.SCALE_MIN,
        .max = Spacing.SCALE_MAX,
        .step = 5,
    });
    var buffer: [4]u8 = undefined;
    const label = std.mem.print(&buffer, "{d}%", .{value.*}) catch unreachable;
    _ = try ymui.label(ctx, @src(), label, .{ .wrap = .none });
    if (value.* != initial) ctx.refresh(@src());
}

fn number_row(
    ctx: *Context,
    source: std.lang.SourceLocation,
    key: ymui.id.Key,
    title: []const u8,
    unit: []const u8,
    value: *i32,
    range: Range,
) Error!void {
    const initial = value.*;
    const scale = ctx.metrics.line / 20;
    const row = try controls.settings_row_begin(ctx, source, .{
        .key = key,
        .title = title,
        .dirty = initial != range.default,
        .control_width = STEPPER_WIDTH * scale,
    });
    defer controls.settings_row_end(ctx);
    if (row.reset) value.* = range.default;
    if (try ymui.button(ctx, @src(), "−", .{
        .tag = "spacing_less",
        .disabled = value.* <= range.min,
    })) value.* -= 1;
    // The number has at most two digits, a space and a two-letter unit.
    var buffer: [5]u8 = undefined;
    const label = std.mem.print(&buffer, "{d} {s}", .{ value.*, unit }) catch unreachable;
    _ = try ymui.row_begin(ctx, @src(), .{
        .width = .{ .fixed = 52 * scale },
        .align_x = .center,
        .align_y = .center,
    });
    _ = try ymui.label(ctx, @src(), label, .{ .wrap = .none });
    ymui.row_end(ctx);
    if (try ymui.button(ctx, @src(), "+", .{
        .tag = "spacing_more",
        .disabled = value.* >= range.max,
    })) value.* += 1;
    if (value.* != initial) ctx.refresh(@src());
}
