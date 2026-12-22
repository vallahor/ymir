//! Edit the local layout values in Appearance.
const std = @import("std");
const titan = @import("titan");
const elements = titan.elements;
const div = elements.div;
const controls = @import("settings_controls.zig");
const SectionHeader = titan.components.SectionHeader;
const SettingsRow = titan.components.SettingsRow;
const Spacing = @import("../../layouts/shell/spacing.zig");
const FontSettings = @import("FontSettings.zig");
const Context = titan.Context;
const Error = titan.context.Error;

const Range = struct {
    default: i32,
    min: i32,
    max: i32,
    interface_font: bool = false,
    description: []const u8 = "",
};
const STEPPER_WIDTH = 136;

pub fn draw(
    ctx: *Context,
    spacing: *Spacing,
    fonts: *FontSettings,
    ui_font: *i32,
    code_font: *i32,
) Error!void {
    try SectionHeader.new("Fonts").show(ctx, @src());
    try fonts.draw_field(ctx, .ui);
    try number_row(ctx, @src(), .none, "Interface font size", "pt", ui_font, .{
        .default = Spacing.UI_FONT_DEFAULT,
        .min = Spacing.UI_FONT_MIN,
        .max = Spacing.UI_FONT_MAX,
        .interface_font = true,
        .description = "Text size in the sidebar, the chat and the menus, in points. " ++
            "Interface size scales everything at once",
    });
    try fonts.draw_field(ctx, .code);
    try number_row(ctx, @src(), .none, "Code font size", "pt", code_font, .{
        .default = Spacing.CODE_FONT_DEFAULT,
        .min = Spacing.CODE_FONT_MIN,
        .max = Spacing.CODE_FONT_MAX,
        .description = "Text size of code blocks, diffs and file views, in points",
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
        const key: titan.id.Key = .{ .number = @backingInt(gap) };
        try number_row(ctx, @src(), key, titles.get(gap), "px", &value, .{
            .default = Spacing.DEFAULT.value(gap),
            .min = 0,
            .max = Spacing.GAP_MAX,
        });
        spacing.set(gap, value);
    }
    try number_row(ctx, @src(), .none, "Sidebar subagent rows", "px", &spacing.subagent_row, .{
        .default = Spacing.DEFAULT.subagent_row,
        .min = Spacing.SUBAGENT_ROW_MIN,
        .max = Spacing.SUBAGENT_ROW_MAX,
    });
    try number_row(ctx, @src(), .none, "Sidebar icons", "px", &spacing.sidebar_icon, .{
        .default = Spacing.DEFAULT.sidebar_icon,
        .min = Spacing.SIDEBAR_ICON_MIN,
        .max = Spacing.SIDEBAR_ICON_MAX,
    });
}

fn scale_row(ctx: *Context, value: *i32) Error!void {
    const initial = value.*;
    const row = try SettingsRow.new("Spacing")
        .description("Scale all vertical gaps in the chat. Set each gap below.")
        .dirty(initial != Spacing.DEFAULT.scale)
        .control_below(true)
        .begin(ctx, @src());
    defer SettingsRow.end(ctx);
    if (row.reset) value.* = Spacing.DEFAULT.scale;
    _ = try titan.Slider.new(.none).value_int(value).min(Spacing.SCALE_MIN)
        .max(Spacing.SCALE_MAX).step(5).tag("spacing_scale").label("Spacing").show(ctx, @src());
    var buffer: [4]u8 = undefined;
    const label = std.mem.print(&buffer, "{d}%", .{value.*}) catch unreachable;
    _ = try titan.label(ctx, @src(), label, .{ .wrap = .none });
    if (value.* != initial) ctx.refresh(@src());
}

fn number_row(
    ctx: *Context,
    source: std.lang.SourceLocation,
    key: titan.id.Key,
    title: []const u8,
    unit: []const u8,
    value: *i32,
    range: Range,
) Error!void {
    const initial = value.*;
    const scale = ctx.metrics.line / 20;
    const row = try SettingsRow.new(title)
        .key(key)
        .description(range.description)
        .dirty(initial != range.default)
        .control_width(STEPPER_WIDTH * scale)
        .begin(ctx, source);
    defer SettingsRow.end(ctx);
    if (row.reset) value.* = range.default;
    const less = if (range.interface_font)
        try titan.IconButton.button(ctx, @src(), .chevron_down, .{
            .accessible_label = "Decrease interface font size",
            .tooltip_text = "Decrease interface font size",
            .tag = "interface_font_less",
            .disabled = value.* <= range.min,
        })
    else
        try titan.Button.wide(ctx, @src(), "−", .{
            .tag = "spacing_less",
            .disabled = value.* <= range.min,
        });
    if (less) value.* -= 1;
    // The number has at most two digits, a space and a two-letter unit.
    var buffer: [5]u8 = undefined;
    const label = std.mem.print(&buffer, "{d} {s}", .{ value.*, unit }) catch unreachable;
    {
        var tree = elements.open(ctx);
        defer tree.close();
        try tree.lower(ctx, div().at(@src()).w(.{ .fixed = 52 * scale }).justify_center()
            .items_center().child(elements.text(label).whitespace_nowrap()));
    }
    const more = if (range.interface_font)
        try titan.IconButton.button(ctx, @src(), .chevron_up, .{
            .accessible_label = "Increase interface font size",
            .tooltip_text = "Increase interface font size",
            .tag = "interface_font_more",
            .disabled = value.* >= range.max,
        })
    else
        try titan.Button.wide(ctx, @src(), "+", .{
            .tag = "spacing_more",
            .disabled = value.* >= range.max,
        });
    if (more) value.* += 1;
    if (value.* != initial) ctx.refresh(@src());
}
