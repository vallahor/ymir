//! The centered Settings page, its sections, and responsive rows.

const std = @import("std");
const command = @import("command.zig");
const context = @import("context.zig");
const element = @import("element.zig");
const id_file = @import("id.zig");
const metrics = @import("metrics.zig");
const tooltip = @import("tooltip.zig");

const Context = context.Context;
const Error = context.Error;
const Id = id_file.Id;
const Key = id_file.Key;
const SourceLocation = std.lang.SourceLocation;

pub const PageOptions = struct {
    /// The maximum in the frame's unit. Null uses the scaled page width.
    max_width: ?f32 = null,
    key: Key = .none,
    tag: []const u8 = "",
};

pub const SectionOptions = struct {
    key: Key = .none,
};

pub const RowOptions = struct {
    key: Key = .none,
    tag: []const u8 = "",
    title: []const u8,
    description: []const u8 = "",
    /// The value is not the default: the reset icon shows.
    dirty: bool = false,
    /// The width of the control when known before its first layout (stacking).
    control_width: ?f32 = null,
};

pub const Row = struct { id: Id, reset: bool, stacked: bool };

/// Opens the content column. The outer column centers it in the caller's available width.
pub fn page_column_begin(ctx: *Context, src: SourceLocation, options: PageOptions) Error!Id {
    _ = try element.box_begin(ctx, src, .{
        .key = options.key,
        .direction = .column,
        .width = .grow,
        .align_x = .center,
    });
    errdefer ctx.close();
    const id = try element.box_begin(ctx, @src(), .{
        .tag = options.tag,
        .direction = .column,
        .width = .grow,
        .width_max = options.max_width orelse scaled(ctx, 720, 90),
        .padding_x = .xxl,
        .padding_bottom = if (ctx.metrics.unit == .pixel) .xxxl else .xxl,
    });
    errdefer ctx.close();
    try space_above(ctx, scaled(ctx, 20, 2));
    return id;
}

pub fn page_column_end(ctx: *Context) void {
    ctx.close();
    ctx.close();
}

/// A heading followed by a rule across the content column.
pub fn section_header(
    ctx: *Context,
    src: SourceLocation,
    title: []const u8,
    options: SectionOptions,
) Error!void {
    _ = try element.box_begin(ctx, src, .{
        .key = options.key,
        .direction = .column,
        .width = .grow,
        .padding_bottom = .sm,
    });
    defer ctx.close();
    try space_above(ctx, scaled(ctx, 14, 1));
    {
        _ = try element.box_begin(ctx, @src(), .{
            .width = .grow,
            .height_min = scaled(ctx, 24, 1),
            .align_y = .center,
            .semantic = .heading,
            .accessible_label = title,
        });
        defer ctx.close();
        _ = try element.label(ctx, @src(), title, .{ .role = .bold, .color = .strong });
    }
    _ = try element.box_begin(ctx, @src(), .{
        .width = .grow,
        .height = .{ .fixed = @floatFromInt(ctx.metrics.border(.hairline)) },
        .border = .hairline,
        .border_sides = .{ .left = false, .right = false, .bottom = false },
    });
    ctx.close();
}

const Measure = struct {
    unit: metrics.Unit = .cell,
    line: f32 = 0,
    viewport_width: f32 = 0,
    row_width: ?f32 = null,
    control_width: f32 = 0,
    control_height: f32 = 0,
};

/// Opens the control slot. Put the control or controls in it, then call `settings_row_end`.
pub fn settings_row_begin(ctx: *Context, src: SourceLocation, options: RowOptions) Error!Row {
    const id = try ctx.make_id(src, options.key);
    const measure = try row_measure(ctx, id);
    const row_width = measure.row_width orelse ctx.metrics.size.width;
    const control_width = options.control_width orelse measure.control_width;
    std.debug.assert(std.math.isFinite(control_width) and control_width >= 0);
    const text_room = ctx.metrics.gap(.xxl) + scaled(ctx, 160, 20);
    const stacked = control_width > row_width - text_room;
    try element.box_open(ctx, id, .{
        .tag = options.tag,
        .direction = if (stacked) .column else .row,
        .width = .grow,
        .height_min = scaled(ctx, 36, 1),
        .padding_y = .row_gap,
        .gap = if (stacked) .md else .xxl,
        .border = .hairline,
        .border_sides = .{ .left = false, .right = false, .top = false },
    });
    errdefer ctx.close();
    const line = ctx.metrics.control_height(.medium);
    const title_height = if (stacked) line else @max(line, measure.control_height);
    const reset = try row_text(ctx, options, title_height);
    _ = try element.box_begin(ctx, control_source(), .{
        .height_min = line,
        .align_y = .center,
        .gap = .md,
    });
    return .{ .id = id, .reset = reset, .stacked = stacked };
}

pub fn settings_row_end(ctx: *Context) void {
    ctx.close();
    ctx.close();
}

fn control_source() SourceLocation {
    return @src();
}

fn row_measure(ctx: *Context, id: Id) Error!Measure {
    const saved = try ctx.state(Measure, id, 0, .{});
    const row = ctx.box_of(id);
    const control = ctx.box_of(id_file.make(id, control_source(), .none));
    var next: Measure = .{
        .unit = ctx.metrics.unit,
        .line = ctx.metrics.line,
        .viewport_width = ctx.metrics.size.width,
    };
    if (saved.unit == next.unit and saved.line == next.line) {
        if (row) |box| next.row_width = box.width;
        if (control) |box| {
            next.control_width = box.width;
            next.control_height = box.height;
        }
    }
    // Layout runs after the build. Rebuild when it has a new width to settle the row.
    if (!std.meta.eql(saved.*, next)) ctx.refresh(@src());
    saved.* = next;
    return next;
}

fn row_text(ctx: *Context, options: RowOptions, title_height: f32) Error!bool {
    _ = try element.box_begin(ctx, @src(), .{ .direction = .column, .width = .grow });
    defer ctx.close();
    const reset = line: {
        _ = try element.box_begin(ctx, @src(), .{
            .width = .grow,
            .height_min = title_height,
            .gap = .sm,
            .align_y = .center,
        });
        defer ctx.close();
        _ = try element.label(ctx, @src(), options.title, .{ .wrap = .none });
        break :line if (options.dirty) try reset_button(ctx) else false;
    };
    if (options.description.len > 0) {
        _ = try element.label(ctx, @src(), options.description, .{
            .role = .small,
            .color = .muted,
        });
    }
    return reset;
}

fn reset_button(ctx: *Context) Error!bool {
    const id = try ctx.make_id(@src(), .none);
    const hit = try element.interact(ctx, @src(), id, .{});
    const resolved = try element.resolve_hover(ctx, @src(), id, .icon, hit.states(false, false));
    const side: element.Sizing = .{ .fixed = scaled(ctx, 20, 1) };
    try element.styled_open(ctx, id, resolved, .{
        .width = side,
        .height = side,
        .align_x = .center,
        .align_y = .center,
        .overlay_border = true,
        .semantic = .button,
        .accessible_label = "Reset",
    });
    defer ctx.close();
    try tooltip.Tooltip.new(id).text("Reset to default").side(.below).show(ctx);
    const icon: command.Icon = .rotate_ccw;
    _ = try element.label(ctx, @src(), icon.glyph(), .{
        .color = .muted,
        .mods = resolved.focus_mark(&ctx.metrics),
        .wrap = .none,
        .icon = icon,
        .icon_size = .medium,
    });
    return hit.fired();
}

fn scaled(ctx: *const Context, pixels: f32, cells: f32) f32 {
    return switch (ctx.metrics.unit) {
        .cell => cells,
        .pixel => pixels * ctx.metrics.line / 20,
    };
}

fn space_above(ctx: *Context, height: f32) Error!void {
    _ = try element.box_begin(ctx, @src(), .{ .height = .{ .fixed = @round(height) } });
    ctx.close();
}

test {
    _ = @import("settings_row_test.zig");
}
