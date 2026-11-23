//! The kit pages of the gallery: one page per group of components, so a capture shows one
//! group at a time (`ymir --gallery --page NAME`). Each page keeps the values of its controls
//! here; each component adds a section to its page with tags that tests reach.

const std = @import("std");
const context = @import("context.zig");
const element = @import("element.zig");
const component = @import("component.zig");
const checkbox_file = @import("checkbox.zig");
const radio_file = @import("radio.zig");
const select_file = @import("select.zig");
const text_input = @import("text_input.zig");
const metrics = @import("metrics.zig");
const buttons = @import("buttons.zig");
const badges = @import("badge.zig");
const progress = @import("progress.zig");

const GalleryKit = @This();
const Context = context.Context;
const Error = context.Error;

/// The pages; `none` shows the main gallery screen.
pub const Page = enum(u8) { none, forms, values, choices, actions, canvas, tables };

page: Page = .none,

// Each page keeps its fields in its own block below, so the pages change apart.

// forms: fields, settings rows, sections.
forms_wrap: bool = true,
forms_density: u32 = 1,
forms_name: [64]u8 = undefined,
forms_name_len: u32 = 0,
forms_email: [64]u8 = undefined,
forms_email_len: u32 = 0,

// values: sliders and number inputs.
values_level: f32 = 0.4,
values_steps: i32 = 3,
values_low: f32 = 0.2,
values_high: f32 = 0.7,
values_frozen: f32 = 0.5,
values_count: f64 = 42,
values_ratio: f64 = 0.25,
values_frozen_count: f64 = 7,

// choices: checkboxes, radio groups, selects and comboboxes.
check_on: bool = true,
check_off: bool = false,
check_mixed: bool = false,
check_disabled: bool = true,
check_invalid: bool = false,
radio_vertical: u32 = 0,
radio_horizontal: u32 = 2,
theme: u32 = 0,
fruit: u32 = 0,
fruit_filter_bytes: [32]u8 = undefined,
fruit_filter_len: u32 = 0,
locked: u32 = 1,

// actions: button variants, badges, key caps, spinners and progress.

/// The clicks and key activations of the buttons on the actions page.
actions_fired: u32 = 0,

// canvas: no interactive state.
// tables: the selected body row of the virtual table.
tables_selected: ?u32 = null,

pub fn run(kit: *GalleryKit, ctx: *Context) Error!void {
    std.debug.assert(kit.page != .none);
    _ = try component.column_begin(ctx, @src(), .{
        .tag = "gallery_kit",
        .width = .grow,
        .height = .grow,
        .padding = .md,
        .gap = .md,
        .fill = .background,
    });
    _ = try element.label(ctx, @src(), @tagName(kit.page), .{ .role = .h2, .wrap = .none });
    try component.divider(ctx, @src(), .{});
    switch (kit.page) {
        .none => unreachable,
        .forms => try kit.forms(ctx),
        .values => try kit.values(ctx),
        .choices => try kit.choices(ctx),
        .actions => try kit.actions(ctx),
        .canvas => canvas_page(ctx) catch |err| switch (err) {
            error.OutOfMemory, error.CanvasFull => return error.CommandsFull,
            error.InvalidGeometry => unreachable,
            else => |context_error| return context_error,
        },
        .tables => try kit.tables(ctx),
    }
    component.column_end(ctx);
}

/// Fields, settings rows and section headers.
fn forms(kit: *GalleryKit, ctx: *Context) Error!void {
    const settings = @import("settings_row.zig");
    const field = @import("field.zig");
    const input = @import("text_input.zig");
    const pixel = ctx.metrics.unit == .pixel;
    const scale = ctx.metrics.line / 20;
    const line = ctx.metrics.control_height(.medium);
    _ = try settings.page_column_begin(ctx, @src(), .{ .tag = "forms_column" });
    defer settings.page_column_end(ctx);

    try settings.section_header(ctx, @src(), "Preferences", .{});
    {
        const row = try settings.settings_row_begin(ctx, @src(), .{
            .tag = "forms_wrap_row",
            .title = "Wrap text",
            .description = "Wrap long lines so the whole message stays visible. " ++
                "This applies to messages and previews, but not to terminal output.",
            .dirty = kit.forms_wrap,
        });
        defer settings.settings_row_end(ctx);
        if (row.reset) {
            kit.forms_wrap = false;
            ctx.refresh(@src());
        }
        if (try component.toggle(ctx, @src(), "Wrap", &kit.forms_wrap, .{
            .tag = "forms_wrap",
        })) ctx.refresh(@src());
    }
    {
        const width: f32 = if (pixel) 240 * scale else 24;
        _ = try settings.settings_row_begin(ctx, @src(), .{
            .tag = "forms_name_row",
            .title = "Display name",
            .description = "Use this name in shared workspaces.",
            .control_width = width,
        });
        defer settings.settings_row_end(ctx);
        std.debug.assert(kit.forms_name_len <= kit.forms_name.len);
        var buffer: input.TextBuffer = .{ .bytes = &kit.forms_name, .len = kit.forms_name_len };
        _ = try input.text_input(ctx, @src(), &buffer, .{
            .tag = "forms_name",
            .accessible_label = "Display name",
            .placeholder = "Your name",
            .width = .{ .fixed = width },
            .height = if (pixel) .{ .fixed = line } else null,
        });
        kit.forms_name_len = buffer.len;
    }
    {
        _ = try settings.settings_row_begin(ctx, @src(), .{
            .tag = "forms_density_row",
            .title = "Density",
            .description = "Choose how much space each list item uses.",
        });
        defer settings.settings_row_end(ctx);
        const densities: []const []const u8 = &.{ "Compact", "Default", "Spacious" };
        _ = try component.segmented(ctx, @src(), densities, &kit.forms_density, .{
            .tag = "forms_density",
            .accessible_label = "Density",
        });
    }

    try settings.section_header(ctx, @src(), "Validation", .{});
    const form_field = try field.field_begin(ctx, @src(), .{
        .tag = "forms_email_field",
        .label = "Email",
        .description = "Use your work address for notifications.",
        .error_text = if (kit.forms_email_len == 0) "Enter a work email address." else "",
        .required = true,
    });
    defer field.field_end(ctx);
    std.debug.assert(kit.forms_email_len <= kit.forms_email.len);
    var buffer: input.TextBuffer = .{ .bytes = &kit.forms_email, .len = kit.forms_email_len };
    const result = try input.text_input(ctx, @src(), &buffer, .{
        .tag = "forms_email",
        .accessible_label = "Email",
        .placeholder = "name@example.com",
        .width = .grow,
        .height = if (pixel) .{ .fixed = line } else null,
        .invalid = form_field.invalid,
    });
    if (result.changed) ctx.refresh(@src());
    kit.forms_email_len = buffer.len;
}

/// Sliders, range sliders and number inputs.
fn values(kit: *GalleryKit, ctx: *Context) Error!void {
    const slider_file = @import("slider.zig");
    const number_file = @import("number_input.zig");
    _ = try element.label(ctx, @src(), "Sliders and number inputs", .{ .color = .muted });
    const row: element.BoxOptions = .{ .align_y = .center, .gap = .md };
    var bytes: [32]u8 = undefined;

    _ = try component.row_begin(ctx, @src(), row);
    _ = try slider_file.slider(ctx, @src(), &kit.values_level, .{
        .tag = "values_slider",
        .accessible_label = "Level",
    });
    const level = std.mem.print(&bytes, "{d:.2}", .{kit.values_level}) catch unreachable;
    _ = try element.label(ctx, @src(), level, .{ .tag = "values_slider_label", .wrap = .none });
    component.row_end(ctx);

    _ = try component.row_begin(ctx, @src(), row);
    _ = try slider_file.slider_int(ctx, @src(), &kit.values_steps, .{
        .tag = "values_slider_int",
        .accessible_label = "Steps",
        .min = 0,
        .max = 10,
    });
    const steps = std.mem.print(&bytes, "{d}", .{kit.values_steps}) catch unreachable;
    _ = try element.label(ctx, @src(), steps, .{ .wrap = .none });
    component.row_end(ctx);

    _ = try component.row_begin(ctx, @src(), row);
    _ = try slider_file.range_slider(ctx, @src(), &kit.values_low, &kit.values_high, .{
        .tag = "values_range",
        .accessible_label = "Range",
    });
    const range = std.mem.print(&bytes, "{d:.2} to {d:.2}", .{
        kit.values_low,
        kit.values_high,
    }) catch unreachable;
    _ = try element.label(ctx, @src(), range, .{ .wrap = .none });
    component.row_end(ctx);

    _ = try slider_file.slider(ctx, @src(), &kit.values_frozen, .{
        .tag = "values_slider_disabled",
        .accessible_label = "Disabled",
        .disabled = true,
    });

    _ = try component.row_begin(ctx, @src(), row);
    _ = try number_file.number_input(ctx, @src(), &kit.values_count, .{
        .tag = "values_number",
        .accessible_label = "Count",
    });
    _ = try number_file.number_input(ctx, @src(), &kit.values_ratio, .{
        .tag = "values_number_decimal",
        .accessible_label = "Ratio",
        .max = 1,
        .step = 0.05,
        .decimals = 2,
    });
    _ = try number_file.number_input(ctx, @src(), &kit.values_frozen_count, .{
        .tag = "values_number_disabled",
        .accessible_label = "Disabled",
        .disabled = true,
    });
    component.row_end(ctx);
}

/// Checkboxes, radio groups, selects and comboboxes.
fn choices(kit: *GalleryKit, ctx: *Context) Error!void {
    const checkbox = checkbox_file.checkbox;
    _ = try element.label(ctx, @src(), "Checkboxes, radios and selects", .{ .color = .muted });
    _ = try component.row_begin(ctx, @src(), .{ .gap = .lg, .align_y = .center });
    _ = try checkbox(ctx, @src(), "On", &kit.check_on, .{ .tag = "check_on" });
    _ = try checkbox(ctx, @src(), "Off", &kit.check_off, .{ .tag = "check_off" });
    _ = try checkbox(ctx, @src(), "Mixed", &kit.check_mixed, .{
        .tag = "check_mixed",
        .mixed = !kit.check_mixed,
    });
    _ = try checkbox(ctx, @src(), "Disabled", &kit.check_disabled, .{
        .tag = "check_disabled",
        .disabled = true,
    });
    _ = try checkbox(ctx, @src(), "Invalid", &kit.check_invalid, .{
        .tag = "check_invalid",
        .invalid = !kit.check_invalid,
    });
    component.row_end(ctx);
    const sizes: []const []const u8 = &.{ "Small", "Medium", "Large", "Huge" };
    const sizes_off: []const bool = &.{ false, false, false, true };
    _ = try component.row_begin(ctx, @src(), .{ .gap = .xl });
    _ = try radio_file.radio_group(ctx, @src(), &kit.radio_vertical, sizes, .{
        .tag = "radio_vertical",
        .accessible_label = "Size",
        .disabled_items = sizes_off,
    });
    const sides: []const []const u8 = &.{ "Left", "Center", "Right" };
    const sides_off: []const bool = &.{ false, true, false };
    _ = try radio_file.radio_group(ctx, @src(), &kit.radio_horizontal, sides, .{
        .tag = "radio_horizontal",
        .accessible_label = "Align",
        .orientation = .horizontal,
        .disabled_items = sides_off,
    });
    component.row_end(ctx);
    _ = try component.row_begin(ctx, @src(), .{ .gap = .lg, .align_y = .center });
    _ = try select_file.select(ctx, @src(), &kit.theme, &THEMES, .{
        .tag = "select_theme",
        .accessible_label = "Theme",
    });
    var filter: text_input.TextBuffer = .{
        .bytes = &kit.fruit_filter_bytes,
        .len = kit.fruit_filter_len,
    };
    _ = try select_file.combobox(ctx, @src(), &kit.fruit, &FRUITS, &filter, .{
        .tag = "combo_fruit",
        .accessible_label = "Fruit",
    });
    kit.fruit_filter_len = filter.len;
    _ = try select_file.select(ctx, @src(), &kit.locked, &THEMES, .{
        .tag = "select_locked",
        .accessible_label = "Locked theme",
        .disabled = true,
    });
    component.row_end(ctx);
}

const THEMES = [_][]const u8{ "Dark", "Light", "Dim", "Solarized", "High contrast" };
const FRUITS = [_][]const u8{
    "Apple",      "Apricot", "Avocado",   "Banana",     "Blackberry",  "Blueberry",
    "Cherry",     "Coconut", "Cranberry", "Date",       "Dragonfruit", "Durian",
    "Elderberry", "Fig",     "Grape",     "Grapefruit", "Guava",       "Kiwi",
    "Lemon",      "Lime",    "Lychee",    "Mango",      "Melon",       "Nectarine",
    "Orange",     "Papaya",  "Peach",     "Pear",       "Pineapple",   "Plum",
};

/// Button variants and sizes, badges, key caps, spinners and progress bars.
fn actions(kit: *GalleryKit, ctx: *Context) Error!void {
    for (std.enums.values(buttons.Variant)) |variant| {
        _ = try component.row_begin(ctx, @src(), .{
            .key = .{ .number = @backingInt(variant) },
            .gap = .sm,
            .align_y = .center,
        });
        _ = try element.label(ctx, @src(), @tagName(variant), .{ .color = .muted, .wrap = .none });
        for (std.enums.values(metrics.ControlSize)) |size| {
            const first = variant == .primary and size == .default;
            if (try buttons.button(ctx, @src(), "Save", .{
                .key = .{ .number = @backingInt(size) },
                .tag = if (first) "primary_save" else "",
                .variant = variant,
                .size = size,
            })) kit.actions_fired += 1;
        }
        if (try buttons.button(ctx, @src(), "Done", .{
            .variant = variant,
            .icon = .check,
            .trailing_icon = .chevron_down,
        })) kit.actions_fired += 1;
        _ = try buttons.button(ctx, @src(), "Saving", .{ .variant = variant, .loading = true });
        _ = try buttons.button(ctx, @src(), "Off", .{ .variant = variant, .disabled = true });
        component.row_end(ctx);
    }
    _ = try component.row_begin(ctx, @src(), .{ .gap = .sm, .align_y = .center });
    for (std.enums.values(buttons.Variant)) |variant| {
        if (try buttons.icon_only(ctx, @src(), .settings, .{
            .key = .{ .number = @backingInt(variant) },
            .variant = variant,
            .accessible_label = "Settings",
            .tooltip_text = "Settings",
        })) kit.actions_fired += 1;
    }
    component.row_end(ctx);
    _ = try component.row_begin(ctx, @src(), .{ .gap = .sm, .align_y = .center });
    for (std.enums.values(badges.Tone)) |tone| {
        try badges.badge(ctx, @src(), @tagName(tone), .{
            .key = .{ .number = @backingInt(tone) },
            .tone = tone,
        });
    }
    try badges.kbd(ctx, @src(), "Cmd+K", .{ .tag = "kbd" });
    component.row_end(ctx);
    _ = try component.row_begin(ctx, @src(), .{ .gap = .sm, .align_y = .center });
    for (std.enums.values(metrics.ControlSize)) |size| {
        try progress.spinner(ctx, @src(), .{
            .key = .{ .number = @backingInt(size) },
            .size = size,
        });
    }
    component.row_end(ctx);
    _ = try component.column_begin(ctx, @src(), .{ .width = .grow, .gap = .sm });
    const parts = [_]?f32{ 0, 0.4, 1, null };
    for (parts, 0..) |value, index| {
        try progress.progress_bar(ctx, @src(), value, .{ .key = .{ .number = index } });
    }
    component.column_end(ctx);
}
/// Native rectangles and labels, geometry, a clipped group and a scaled group.
fn canvas_page(ctx: *Context) @import("canvas.zig").Error!void {
    const Canvas = @import("canvas.zig");
    const unit: f32 = if (ctx.metrics.unit == .cell) 1 else 8 * ctx.metrics.line / 20;
    const drawing = try Canvas.canvas_begin(ctx, @src(), .{
        .tag = "canvas_example",
        .height = .{ .fixed = 18 * unit },
        .label = "Canvas shapes, a clip, a scaled group, and three arcs",
    });
    defer Canvas.canvas_end(ctx);
    const box = drawing.rect() orelse return;
    if (box.width <= 0 or box.height <= 0) return;
    const step = @min(unit, box.width / 58);
    try drawing.draw_rect(.{ .width = box.width, .height = box.height }, .{
        .fill = .surface,
        .radius = ctx.metrics.radius(.card),
    });
    try drawing.text(.{ .x = step, .y = step }, "Shapes and arcs", .{ .role = .small });
    try drawing.scale(step, unit);
    try drawing.draw_rect(.{ .x = 1, .y = 5, .width = 9, .height = 4 }, .{
        .fill = .accent,
        .radius = 1,
    });
    try drawing.circle(.{ .x = 16, .y = 7 }, 2.4, .{ .fill = .success });
    try drawing.polygon(&.{
        .{ .x = 21, .y = 9 }, .{ .x = 25, .y = 4 }, .{ .x = 29, .y = 9 },
    }, .{ .fill = .warning, .alpha = 0.65, .stroke = .warning, .stroke_width = 0.18 });
    try drawing.line(.{ .x = 1, .y = 11 }, .{ .x = 29, .y = 11 }, .{
        .color = .accent,
        .width = 0.45,
        .dash = .{ .on = 1.75, .off = 0.7 },
    });
    try drawing.polyline(&.{
        .{ .x = 1, .y = 16 },  .{ .x = 8, .y = 13 },  .{ .x = 15, .y = 16 },
        .{ .x = 22, .y = 13 }, .{ .x = 29, .y = 16 },
    }, .{ .color = .success, .width = 0.45 });
    {
        const clip: Canvas.Rect = .{ .x = 32, .y = 4, .width = 10, .height = 12 };
        try drawing.draw_rect(clip, .{ .fill = .raised });
        try drawing.clip_push(clip);
        defer drawing.clip_pop();
        try drawing.circle(.{ .x = 33, .y = 8 }, 4, .{ .fill = .danger });
        try drawing.circle(.{ .x = 41, .y = 13 }, 4, .{ .fill = .accent });
    }
    try drawing.transform_push();
    defer drawing.transform_pop();
    try drawing.translate(50, 10);
    try drawing.scale(1.25, 0.9);
    for ([_]@import("command.zig").ColorToken{ .accent, .success, .warning }, 0..) |ink, i| {
        const radius = 2 + @as(f32, @floatFromInt(i)) * 1.5;
        try drawing.arc(.{ .x = 0, .y = 0 }, radius, -std.math.pi / 2.0, 4.6, .{
            .color = ink,
            .width = 0.55,
        });
    }
}

/// A table with each alignment, a virtual table, and a borderless summary.
fn tables(kit: *GalleryKit, ctx: *Context) Error!void {
    const Table = @import("table.zig");
    const name_width: f32 = if (ctx.metrics.unit == .cell)
        14
    else
        ctx.metrics.control_height(.large) * 4;
    {
        const columns: []const Table.Column = &.{
            .{ .heading = "Name", .width = .{ .fixed = name_width } },
            .{ .heading = "State", .alignment = .center },
            .{ .heading = "Count", .width = .{ .percent = 0.25 }, .alignment = .right },
        };
        var table = try Table.table_begin(ctx, @src(), columns, 2, .{ .tag = "tables_small" });
        for ([_][3][]const u8{ .{ "Science and design team", "Ready", "17" }, .{
            "Support", "Waiting", "5",
        } }, 0..) |data, index| {
            _ = try table.row(ctx, .{ .body = @intCast(index) }, .{});
            for (data) |value| try table.cell(ctx, value, .{});
            table.row_end(ctx);
        }
        _ = try table.row(ctx, .footer, .{});
        try table.cell(ctx, "Total", .{});
        try table.cell(ctx, "", .{});
        try table.cell(ctx, "22", .{});
        table.row_end(ctx);
        try table.table_end(ctx);
    }
    {
        const columns: []const Table.Column = &.{
            .{ .heading = "Record" },
            .{ .heading = "Queue", .width = .fit },
        };
        var table = try Table.table_begin(ctx, @src(), columns, 1000, .{
            .tag = "tables_virtual",
            .visible_rows = 5,
            .selectable = true,
            .selected = kit.tables_selected,
        });
        for (table.first..table.end) |index| {
            var name: [32]u8 = undefined;
            const label = std.mem.print(&name, "Record {d}", .{index + 1}) catch unreachable;
            if (try table.row(ctx, .{ .body = @intCast(index) }, .{})) {
                kit.tables_selected = @intCast(index);
                ctx.refresh(@src());
            }
            try table.cell(ctx, label, .{});
            try table.cell(ctx, if (index % 2 == 0) "Main" else "Secondary", .{});
            table.row_end(ctx);
        }
        try table.table_end(ctx);
    }
    {
        const columns: []const Table.Column = &.{
            .{ .heading = "Measure", .width = .fit },
            .{ .heading = "Value" },
        };
        var table = try Table.table_begin(ctx, @src(), columns, 1, .{
            .tag = "tables_borderless",
            .variant = .borderless,
            .caption = "Traffic in the last hour",
        });
        _ = try table.row(ctx, .{ .body = 0 }, .{});
        try table.cell(ctx, "Requests", .{});
        try table.cell(ctx, "1200", .{});
        table.row_end(ctx);
        try table.table_end(ctx);
    }
}
