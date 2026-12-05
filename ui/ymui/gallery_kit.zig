//! The kit pages of the gallery: one page per group of components, so a capture shows one
//! group at a time (`ymir --gallery --page NAME`). Each page keeps the values of its controls
//! here; each component adds a section to its page with tags that tests reach.

const std = @import("std");
const Input = @import("input.zig");
const context = @import("context.zig");
const element = @import("element.zig");
const component = @import("component.zig");
const Toggle = @import("kit/toggle.zig");
const PageColumn = @import("kit/page_column.zig");
const SectionHeader = @import("kit/section_header.zig");
const SettingsRow = @import("kit/settings_row.zig");
const Checkbox = @import("checkbox.zig");
const RadioGroup = @import("radio.zig");
const Select = @import("kit/select.zig");
const text_input = @import("text_input.zig");
const metrics = @import("metrics.zig");
const Button = @import("kit/button.zig");
const IconButton = @import("kit/icon_button.zig");
const badges = @import("badge.zig");
const KeyHint = @import("kit/key_hint.zig");
const Badge = @import("kit/badge.zig");
const progress = @import("progress.zig");
const Spinner = @import("kit/spinner.zig");
const Tag = @import("kit/tag.zig");
const chart = @import("chart.zig");
const plot = @import("plot.zig");
const elements = @import("elements.zig");
const ElementsChat = @import("elements_chat.zig");

const GalleryKit = @This();
const Context = context.Context;
const Error = context.Error;

/// The pages; `none` shows the main gallery screen.
pub const Page = enum(u8) {
    none,
    forms,
    values,
    choices,
    actions,
    canvas,
    tables,
    charts,
    plots,
    themes,
    overlays,
    chat,
    content,
    structure,
    images,
    data,
    shell,
    panels,
    editing,
    navigation,
    arrangement,
    dates,
    fields,
    components,
    /// The Chat view of the element API (`elements.zig`).
    elements,
};

page: Page = .none,

// Each page keeps its fields in its own block below, so the pages change apart.

// forms: fields, settings rows, sections.
forms_wrap: bool = true,
forms_wrap_code: bool = false,
forms_density: u32 = 1,
forms_name: [64]u8 = undefined,
forms_name_len: u32 = 0,
forms_email: [64]u8 = undefined,
forms_email_len: u32 = 0,
forms_notes: [256]u8 = undefined,
forms_notes_len: u32 = 0,
forms_password: [32]u8 = "sample-access".* ++ @as([19]u8, @splat(0)),
forms_password_len: u32 = "sample-access".len,

// values: sliders and number inputs.
values_level: f32 = 0.4,
values_steps: i32 = 3,
values_low: f32 = 0.2,
values_high: f32 = 0.7,
values_frozen: f32 = 0.5,
values_gain: f32 = 10,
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
choice_selection: Select.ChoiceSet = plant_choices(&.{ 0, 3 }),
choice_query_bytes: [32]u8 = undefined,
choice_query_len: u32 = 0,
choice_done: bool = false,
choice_theme: u32 = 0,
choice_theme_query: [32]u8 = undefined,
choice_theme_query_len: u32 = 0,

// actions: button variants, badges, key caps, spinners and progress.

/// The clicks and key activations of the buttons on the actions page.
actions_fired: u32 = 0,

// canvas: no interactive state.
// tables: the selected body row of the virtual table.
tables_selected: ?u32 = null,

// charts and plots: the kit keeps the hover cursor and scroll state.

// themes: the selected preset and the state of the preview controls.
themes_active: theme_presets.ThemeId = theme_presets.default_of(.window),
themes_checked: bool = true,
themes_progress: f32 = 0.4,
// overlays: the page owns each open flag and the notice queue.
overlay_dialog_open: bool = false,
overlay_alert_open: bool = false,
overlay_sheet_open: bool = false,
overlay_popover_open: bool = false,
overlay_hover_open: bool = false,
overlay_context_open: bool = false,
overlay_resizable_open: bool = false,
overlay_resizable_size: metrics.Size = .{ .width = 440, .height = 280 },
overlay_dropdown_open: bool = false,
overlay_checked: bool = true,
overlay_radio: u8 = 0,
overlay_toasts: @import("toast_host.zig").Toasts = .{},

// chat: the demonstration log and attachment.
chat_cache: @import("message_scroller.zig").Cache = .{},
chat_count: u32 = 6,
chat_attachment: bool = true,
chat_fade_since_ms: ?u64 = null,
chat_selection: chat_text.Selection = .{ .anchor = 0, .caret = "Café guide".len },
// content: the example owns only the values; controls manage their own transient state.
content_search: [80]u8 = undefined,
content_entry: [80]u8 = undefined,
content_query_len: u32 = 0,
content_name_len: u32 = 0,
content_addon_value: [24]u8 = .{ 'o', 'x', 'o' } ++ @as([21]u8, @splat(0)),
content_addon_length: u32 = 3,
content_addon_submitted: bool = false,
content_saved: bool = false,
content_tag: bool = true,
content_toggle: bool = false,
content_modes: @import("toggle.zig").Selection = .{ .single = 0 },

// structure: the page owns its selections, open flags, visibility and split ratio.
structure_tab: u32 = 0,
structure_pinned: [4]bool = @splat(false),
structure_pill: u32 = 0,
structure_tabs_count: u32 = 4,
structure_open: bool = false,
structure_accordion: [2]bool = .{ false, false },
structure_card_on: bool = false,
structure_alert_open: bool = true,
structure_alert_saved: bool = false,
structure_ratio: f32 = 0.5,

// images: the host registers one sample; cell renderers can leave it absent.
image_source: ?@import("image.zig").ImageId = null,
image_size: ?@import("metrics.zig").Size = null,

// data: list and navigation examples.
data_list_selection: @import("list.zig").Selection = .{},
data_files_pinned: bool = false,
data_tree_state: @import("tree.zig").State = .{},
data_tree_loaded: bool = false,
data_table_state: @import("data_table.zig").State = .{},
data_sort: ?@import("data_table.zig").Sort = null,
data_columns_reversed: bool = false,
data_palette_open: bool = false,
data_palette_state: @import("command_palette.zig").State = .{},
data_command: ?u32 = null,

// shell: navigation and window state belong to the caller.
shell_nav: ShellNav = .workspace,
shell_collapsed: bool = false,
shell_side: @import("sidebar.zig").Side = .left,
shell_menu: bool = false,
shell_details: bool = false,
shell_maximized: bool = false,
shell_action: @import("title_bar.zig").Action = .none,

// panels: mode, selection, dock layout and settings values belong to the caller.
panels_mode: PanelDiff.Mode = .unified,
panels_diff_selection: ?PanelDiff.Selection = null,
panels_layout: PanelDock.Layout = .{},
panels_settings_selection: PanelSettings.Selection = .{},
panels_settings_content: PanelSettings.Content = .{ .draw = panels_setting_control },
panels_query_bytes: [64]u8 = undefined,
panels_query_len: u32 = 0,
panels_wrap: bool = true,
panels_numbers: bool = true,
panels_restore: bool = false,

editing_page: @import("Wave7Editing.zig") = .{},
navigation_page: @import("Wave7Navigation.zig") = .{},
arrangement_page: @import("Wave7Arrangement.zig") = .{},
dates_page: @import("Wave7Dates.zig") = .{},
fields_page: @import("Wave7Fields.zig") = .{},
components_page: @import("ComponentsPage.zig") = .{},
elements_chat: ElementsChat = .sample(3),

pub fn run(kit: *GalleryKit, ctx: *Context) Error!void {
    std.debug.assert(kit.page != .none);
    const prior_alignment = ctx.options.form_ink_alignment;
    ctx.options.form_ink_alignment = true;
    defer ctx.options.form_ink_alignment = prior_alignment;
    if (kit.page == .themes) ctx.options.theme = theme_presets.theme(kit.themes_active);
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
        .charts => try chart_gallery(ctx, &CHART_EXAMPLES),
        .plots => try chart_gallery(ctx, &PLOT_EXAMPLES),
        .themes => try kit.themes_page(ctx),
        .overlays => try kit.overlays(ctx),
        .chat => kit.chat(ctx) catch |err| switch (err) {
            error.CacheFull,
            error.WindowFull,
            error.TooManyMessages,
            error.TextViewLimit,
            => return error.ElementsFull,
            error.InvalidWidth,
            error.InvalidHeight,
            error.InvalidHistory,
            error.InvalidTextView,
            => unreachable,
            else => |context_error| return context_error,
        },
        .content => try kit.content_page(ctx),
        .structure => try kit.structure(ctx),
        .images => try kit.images_page(ctx),
        .data => try kit.data_page(ctx),
        .shell => try kit.shell_page(ctx),
        .panels => try kit.panels_page(ctx),
        .editing => try kit.editing_page.draw(ctx),
        .navigation => try kit.navigation_page.draw(ctx),
        .arrangement => try kit.arrangement_page.draw(ctx),
        .dates => try kit.dates_page.draw(ctx),
        .fields => try kit.fields_page.draw(ctx),
        .components => try kit.components_page.draw(ctx),
        .elements => try elements.mount(ctx, ElementsChat, &kit.elements_chat, ElementsChat.render),
    }
    component.column_end(ctx);
}

/// Fields, settings rows and section headers.
fn forms(kit: *GalleryKit, ctx: *Context) Error!void {
    const Field = @import("field.zig");
    const input = @import("text_input.zig");
    const pixel = ctx.metrics.unit == .pixel;
    const scale = ctx.metrics.line / 20;
    const line = ctx.metrics.control_height(.medium);
    _ = try PageColumn.new().tag("forms_column").begin(ctx, @src());
    defer PageColumn.end(ctx);

    try SectionHeader.new("Preferences").show(ctx, @src());
    {
        const row = try SettingsRow.new("Wrap text")
            .tag("forms_wrap_row")
            .description("Wrap long lines so the whole message stays visible. " ++
                "This applies to messages and previews, but not to terminal output.")
            .dirty(kit.forms_wrap)
            .begin(ctx, @src());
        defer SettingsRow.end(ctx);
        if (row.reset) {
            kit.forms_wrap = false;
            ctx.refresh(@src());
        }
        if (try Toggle.draw(ctx, @src(), "Wrap", &kit.forms_wrap, .{
            .tag = "forms_wrap",
        })) ctx.refresh(@src());
    }
    if (kit.forms_wrap) {
        _ = try SettingsRow.new("Wrap code blocks")
            .tag("forms_wrap_code_row")
            .description("Break long lines inside fenced code blocks too.")
            .child(true)
            .begin(ctx, @src());
        defer SettingsRow.end(ctx);
        if (try Toggle.draw(ctx, @src(), "Wrap code", &kit.forms_wrap_code, .{
            .tag = "forms_wrap_code",
        })) ctx.refresh(@src());
    }
    {
        const width: f32 = if (pixel) 240 * scale else 24;
        _ = try SettingsRow.new("Display name")
            .tag("forms_name_row")
            .description("Use this name in shared workspaces.")
            .control_width(width)
            .begin(ctx, @src());
        defer SettingsRow.end(ctx);
        std.debug.assert(kit.forms_name_len <= kit.forms_name.len);
        var buffer: input.TextBuffer = .{ .bytes = &kit.forms_name, .len = kit.forms_name_len };
        _ = try Input.new(.none).value(&buffer)
            .tag("forms_name")
            .label("Display name")
            .placeholder("Your name")
            .width(.{ .fixed = width })
            .height(if (pixel) .{ .fixed = line } else null)
            .show(ctx, @src());
        kit.forms_name_len = buffer.len;
    }
    {
        _ = try SettingsRow.new("Density")
            .tag("forms_density_row")
            .description("Choose how much space each list item uses.")
            .begin(ctx, @src());
        defer SettingsRow.end(ctx);
        const densities: []const []const u8 = &.{ "Compact", "Default", "Spacious" };
        _ = try component.segmented(ctx, @src(), densities, &kit.forms_density, .{
            .tag = "forms_density",
            .accessible_label = "Density",
        });
    }

    try kit.forms_password_field(ctx);
    try kit.forms_textarea(ctx);
    try SectionHeader.new("Validation").show(ctx, @src());
    const form_field = try Field.new(.none).tag("forms_email_field").label("Email")
        .description("Use your work address for notifications.")
        .error_text(if (kit.forms_email_len == 0) "Enter a work email address." else "")
        .required(true).begin(ctx, @src());
    defer Field.end(ctx);
    std.debug.assert(kit.forms_email_len <= kit.forms_email.len);
    var buffer: input.TextBuffer = .{ .bytes = &kit.forms_email, .len = kit.forms_email_len };
    const result = try Input.new(.none).value(&buffer)
        .tag("forms_email")
        .label("Email")
        .placeholder("name@example.com")
        .width(.grow)
        .height(if (pixel) .{ .fixed = line } else null)
        .invalid(form_field.invalid)
        .show(ctx, @src());
    if (result.changed) ctx.refresh(@src());
    kit.forms_email_len = buffer.len;
}

fn forms_password_field(kit: *GalleryKit, ctx: *Context) Error!void {
    _ = try element.label(ctx, @src(), "Password", .{});
    const pixel = ctx.metrics.unit == .pixel;
    var buffer: text_input.TextBuffer = .{
        .bytes = &kit.forms_password,
        .len = kit.forms_password_len,
    };
    _ = try Input.new(.none).value(&buffer)
        .tag("forms_password")
        .label("Password")
        .placeholder("Enter a password")
        .width(.fit)
        .height(if (pixel) .{ .fixed = ctx.metrics.control_height(.medium) } else null)
        .presentation(.password_with_reveal)
        .clear_button(true)
        .escape(.clear)
        .show(ctx, @src());
    kit.forms_password_len = buffer.len;
}

fn forms_textarea(kit: *GalleryKit, ctx: *Context) Error!void {
    _ = try element.label(ctx, @src(), "Notes", .{});
    const width: f32 = if (ctx.metrics.unit == .pixel) 320 * ctx.metrics.line / 20 else 32;
    const inset: f32 = @floatFromInt(element.box_padding(&ctx.metrics, .text_pad, .hairline));
    const caret: f32 = @floatFromInt(ctx.metrics.border(.thin));
    var notes: text_input.TextBuffer = .{ .bytes = &kit.forms_notes, .len = kit.forms_notes_len };
    _ = try Input.new(.none).value(&notes).tag("forms_notes").label("Notes")
        .placeholder("Add a note").width(.{ .fixed = width }).wrap_width(width - 2 * inset - caret)
        .auto_grow(.{ .min_lines = 2, .max_lines = 4 }).counter(.{ .limit = 160 })
        .show(ctx, @src());
    kit.forms_notes_len = notes.len;
}

/// Sliders, range sliders and number inputs.
fn values(kit: *GalleryKit, ctx: *Context) Error!void {
    const Slider = @import("slider.zig");
    const NumberInput = @import("kit/number_input.zig");
    _ = try element.label(ctx, @src(), "Sliders and number inputs", .{ .color = .muted });
    const row: element.BoxOptions = .{ .align_y = .center, .gap = .md };
    var bytes: [32]u8 = undefined;

    _ = try component.row_begin(ctx, @src(), row);
    _ = try Slider.new(.none).value(&kit.values_level).tag("values_slider").label("Level")
        .show(ctx, @src());
    const level = std.mem.print(&bytes, "{d:.2}", .{kit.values_level}) catch unreachable;
    _ = try element.label(ctx, @src(), level, .{ .tag = "values_slider_label", .wrap = .none });
    component.row_end(ctx);

    _ = try component.row_begin(ctx, @src(), row);
    _ = try Slider.new(.none).value_int(&kit.values_steps).max(10).tag("values_slider_int")
        .label("Steps").show(ctx, @src());
    const steps = std.mem.print(&bytes, "{d}", .{kit.values_steps}) catch unreachable;
    _ = try element.label(ctx, @src(), steps, .{ .wrap = .none });
    component.row_end(ctx);

    _ = try component.row_begin(ctx, @src(), row);
    _ = try Slider.new(.none).values(&kit.values_low, &kit.values_high).tag("values_range")
        .label("Range").show(ctx, @src());
    const range = std.mem.print(&bytes, "{d:.2} to {d:.2}", .{
        kit.values_low,
        kit.values_high,
    }) catch unreachable;
    _ = try element.label(ctx, @src(), range, .{ .wrap = .none });
    component.row_end(ctx);

    _ = try Slider.new(.none).value(&kit.values_frozen).tag("values_slider_disabled")
        .label("Disabled").disabled(true).show(ctx, @src());

    _ = try component.row_begin(ctx, @src(), row);
    _ = try NumberInput.new(.none).value(&kit.values_count).tag("values_number")
        .label("Count").show(ctx, @src());
    _ = try NumberInput.new(.none).value(&kit.values_ratio).max(1).step(0.05).decimals(2)
        .tag("values_number_decimal").label("Ratio").show(ctx, @src());
    _ = try NumberInput.new(.none).value(&kit.values_frozen_count)
        .tag("values_number_disabled").label("Disabled").disabled(true).show(ctx, @src());
    component.row_end(ctx);
    try kit.values_gain_slider(ctx);
}

fn values_gain_slider(kit: *GalleryKit, ctx: *Context) Error!void {
    _ = try component.row_begin(ctx, @src(), .{ .align_y = .center, .gap = .md });
    defer component.row_end(ctx);
    _ = try @import("slider.zig").new(.none).value(&kit.values_gain).tag("values_gain")
        .label("Logarithmic gain").vertical().logarithmic().min(1).max(100)
        .height(.{ .fixed = 5 * ctx.metrics.line }).show(ctx, @src());
    var bytes: [48]u8 = undefined;
    const label = std.mem.print(&bytes, "Logarithmic gain: {d:.1}", .{kit.values_gain});
    _ = try element.label(ctx, @src(), label catch unreachable, .{});
}

/// Checkboxes, radio groups, selects and comboboxes.
fn choices(kit: *GalleryKit, ctx: *Context) Error!void {
    _ = try element.label(ctx, @src(), "Checkboxes, radios and selects", .{ .color = .muted });
    _ = try component.row_begin(ctx, @src(), .{ .gap = .lg, .align_y = .center });
    _ = try Checkbox.new(.none).label("On").checked(&kit.check_on).tag("check_on")
        .show(ctx, @src());
    _ = try Checkbox.new(.none).label("Off").checked(&kit.check_off).tag("check_off")
        .show(ctx, @src());
    _ = try Checkbox.new(.none).label("Mixed").checked(&kit.check_mixed).tag("check_mixed")
        .mixed(!kit.check_mixed).show(ctx, @src());
    _ = try Checkbox.new(.none).label("Disabled").checked(&kit.check_disabled)
        .tag("check_disabled").disabled(true).show(ctx, @src());
    _ = try Checkbox.new(.none).label("Invalid").checked(&kit.check_invalid)
        .tag("check_invalid").invalid(!kit.check_invalid).show(ctx, @src());
    component.row_end(ctx);
    const sizes: []const []const u8 = &.{ "Small", "Medium", "Large", "Huge" };
    const sizes_off: []const bool = &.{ false, false, false, true };
    _ = try component.row_begin(ctx, @src(), .{ .gap = .xl });
    _ = try RadioGroup.new(.none).items(sizes).selected(&kit.radio_vertical)
        .tag("radio_vertical").label("Size").disabled_items(sizes_off).show(ctx, @src());
    const sides: []const []const u8 = &.{ "Left", "Center", "Right" };
    const sides_off: []const bool = &.{ false, true, false };
    _ = try RadioGroup.new(.none).items(sides).selected(&kit.radio_horizontal)
        .tag("radio_horizontal").label("Align").orientation(.horizontal)
        .disabled_items(sides_off).show(ctx, @src());
    component.row_end(ctx);
    _ = try component.row_begin(ctx, @src(), .{ .gap = .lg, .align_y = .center });
    _ = try Select.new(&kit.theme, &THEMES).tag("select_theme").accessible_label("Theme")
        .show(ctx, @src());
    var filter: text_input.TextBuffer = .{
        .bytes = &kit.fruit_filter_bytes,
        .len = kit.fruit_filter_len,
    };
    _ = try Select.new(&kit.fruit, &FRUITS).filter(&filter).tag("combo_fruit")
        .accessible_label("Fruit").show(ctx, @src());
    kit.fruit_filter_len = filter.len;
    _ = try Select.new(&kit.locked, &THEMES).tag("select_locked")
        .accessible_label("Locked theme").disabled(true).show(ctx, @src());
    component.row_end(ctx);
    try kit.choice_example(ctx);
    try kit.select_example(ctx);
}

const CHOICE_ITEMS: []const []const u8 = &.{ "Oak", "Pine", "Elm", "Rose", "Aster", "Iris" };
const CHOICE_GROUPS: []const Select.ChoiceGroup = &.{
    .{ .first = 0, .title = "Trees" },
    .{ .first = 3, .title = "Flowers" },
};

fn plant_choices(indices: []const u32) Select.ChoiceSet {
    std.debug.assert(indices.len <= CHOICE_ITEMS.len);
    var result: Select.ChoiceSet = .empty;
    for (indices) |index| result.set(index);
    return result;
}

fn choice_example(kit: *GalleryKit, ctx: *Context) Error!void {
    _ = try element.label(ctx, @src(), "Choose several plants", .{ .role = .bold });
    var query: text_input.TextBuffer = .{
        .bytes = &kit.choice_query_bytes,
        .len = kit.choice_query_len,
    };
    _ = try component.row_begin(ctx, @src(), .{ .gap = .sm, .align_y = .center });
    const icon_width = ctx.metrics.control_height(.medium);
    const result = try Select.multiple(&kit.choice_selection, CHOICE_ITEMS).filter(&query)
        .with(.{
            .tag = "combo_plants",
            .accessible_label = "Plants",
            .width = if (ctx.metrics.unit == .pixel) icon_width else null,
            .groups = CHOICE_GROUPS,
            .disabled_items = plant_choices(&.{1}),
            .clearable = true,
            .trigger = choice_trigger,
            .footer_label = "Done",
        }).show(ctx, @src());
    kit.choice_query_len = query.len;
    if (result.changed) kit.choice_done = false;
    if (result.footer_fired) kit.choice_done = true;
    var bytes: [24]u8 = undefined;
    const count = std.mem.print(&bytes, "Items: {d}", .{kit.choice_selection.count()});
    _ = try element.label(ctx, @src(), count catch unreachable, .{ .wrap = .none });
    component.row_end(ctx);
    if (kit.choice_done) _ = try element.label(ctx, @src(), "Selection saved", .{});
}

fn choice_trigger(ctx: *Context, value: Select.Trigger) Error!void {
    const icon: @import("command.zig").Icon = .tree;
    _ = try element.label(ctx, @src(), icon.glyph(), .{
        .color = value.color,
        .icon = icon,
        .icon_size = .medium,
        .ink_anchor = .{ .input = value.field },
        .wrap = .none,
    });
}

const THEMES = [_][]const u8{ "Dark", "Light", "Dim", "Solarized", "High contrast" };
const THEME_GROUPS: []const Select.ChoiceGroup = &.{
    .{ .first = 0, .title = "Standard" },
    .{ .first = 3, .title = "Variants" },
};

fn select_example(kit: *GalleryKit, ctx: *Context) Error!void {
    _ = try element.label(ctx, @src(), "Choose one theme", .{ .role = .bold });
    _ = try component.row_begin(ctx, @src(), .{ .gap = .sm, .align_y = .center });
    defer component.row_end(ctx);
    var query: text_input.TextBuffer = .{
        .bytes = &kit.choice_theme_query,
        .len = kit.choice_theme_query_len,
    };
    var disabled: Select.ChoiceSet = .empty;
    disabled.set(1);
    const icon_width = ctx.metrics.control_height(.medium);
    _ = try Select.new(&kit.choice_theme, &THEMES).filter(&query).with(.{
        .tag = "select_search_theme",
        .accessible_label = "Search themes",
        .width = if (ctx.metrics.unit == .pixel) icon_width else null,
        .groups = THEME_GROUPS,
        .disabled_items = disabled,
        .clearable = true,
        .search_placeholder = "Find a theme",
        .empty_label = "No themes match",
        .trigger = theme_choice_trigger,
    }).show(ctx, @src());
    kit.choice_theme_query_len = query.len;
    var bytes: [32]u8 = undefined;
    const value = if (kit.choice_theme < THEMES.len)
        std.mem.print(&bytes, "Current: {s}", .{THEMES[kit.choice_theme]}) catch unreachable
    else
        "No theme selected";
    _ = try element.label(ctx, @src(), value, .{ .wrap = .none });
}

fn theme_choice_trigger(ctx: *Context, value: Select.Trigger) Error!void {
    const icon: @import("command.zig").Icon = .settings;
    _ = try element.label(ctx, @src(), icon.glyph(), .{
        .color = value.color,
        .icon = icon,
        .icon_size = .medium,
        .ink_anchor = .{ .input = value.field },
        .wrap = .none,
    });
}

const FRUITS = [_][]const u8{
    "Apple",      "Apricot", "Avocado",   "Banana",     "Blackberry",  "Blueberry",
    "Cherry",     "Coconut", "Cranberry", "Date",       "Dragonfruit", "Durian",
    "Elderberry", "Fig",     "Grape",     "Grapefruit", "Guava",       "Kiwi",
    "Lemon",      "Lime",    "Lychee",    "Mango",      "Melon",       "Nectarine",
    "Orange",     "Papaya",  "Peach",     "Pear",       "Pineapple",   "Plum",
};

/// Button variants and sizes, badges, key caps, and progress indicators.
fn actions(kit: *GalleryKit, ctx: *Context) Error!void {
    for (std.enums.values(Button.Variant)) |variant| {
        _ = try component.row_begin(ctx, @src(), .{
            .key = .{ .number = @backingInt(variant) },
            .gap = .sm,
            .align_y = .center,
        });
        _ = try element.label(ctx, @src(), @tagName(variant), .{ .color = .muted, .wrap = .none });
        for (std.enums.values(metrics.ControlSize)) |size| {
            const first = variant == .primary and size == .default;
            if (try Button.draw(ctx, @src(), "Save", .{
                .key = .{ .number = @backingInt(size) },
                .tag = if (first) "primary_save" else "",
                .variant = variant,
                .size = size,
            })) kit.actions_fired += 1;
        }
        if (try Button.draw(ctx, @src(), "Done", .{
            .variant = variant,
            .icon = .check,
            .trailing_icon = .chevron_down,
        })) kit.actions_fired += 1;
        _ = try Button.draw(ctx, @src(), "Saving", .{ .variant = variant, .loading = true });
        _ = try Button.draw(ctx, @src(), "Off", .{ .variant = variant, .disabled = true });
        component.row_end(ctx);
    }
    _ = try component.row_begin(ctx, @src(), .{ .gap = .sm, .align_y = .center });
    for (std.enums.values(Button.Variant)) |variant| {
        if (try IconButton.button(ctx, @src(), .settings, .{
            .key = .{ .number = @backingInt(variant) },
            .variant = variant,
            .accessible_label = "Settings",
            .tooltip_text = "Settings",
        })) kit.actions_fired += 1;
    }
    component.row_end(ctx);
    _ = try component.row_begin(ctx, @src(), .{ .gap = .sm, .align_y = .center });
    for (std.enums.values(badges.Tone)) |tone| {
        try Badge.draw(ctx, @src(), @tagName(tone), .{
            .key = .{ .number = @backingInt(tone) },
            .tone = tone,
        });
    }
    try KeyHint.put(ctx, @src(), "Cmd+K", .{ .tag = "kbd" });
    component.row_end(ctx);
    _ = try component.row_begin(ctx, @src(), .{ .gap = .sm, .align_y = .center });
    for (std.enums.values(metrics.ControlSize)) |size| {
        try Spinner.draw(ctx, @src(), .{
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
    try action_ring(ctx);
    try action_clipboard(ctx);
}

fn action_clipboard(ctx: *Context) Error!void {
    const Clipboard = @import("kit/clipboard.zig");
    const path = "build.log";
    _ = try component.row_begin(ctx, @src(), .{ .gap = .sm, .align_y = .center });
    defer component.row_end(ctx);
    _ = try element.label(ctx, @src(), path, .{ .role = .mono, .wrap = .none });
    _ = try Clipboard.draw(ctx, @src(), path, .{ .tag = "copy_icon_example" });
    _ = try Clipboard.draw(ctx, @src(), path, .{
        .tag = "copy_label_example",
        .label = "Copy path",
        .show_label = true,
    });
}

fn action_ring(ctx: *Context) Error!void {
    progress.progress_ring_begin(ctx, @src(), 0.72, .{
        .tag = "upload_ring",
        .tone = .success,
        .accessible_label = "Upload, 72% complete",
    }) catch |err| switch (err) {
        error.OutOfMemory, error.CanvasFull => return error.CommandsFull,
        error.InvalidGeometry => unreachable,
        else => |rest| return rest,
    };
    defer progress.progress_ring_end(ctx);
    _ = try element.label(ctx, @src(), "72%", .{ .role = .bold, .wrap = .none });
}
/// Native rectangles and labels, geometry, a clipped group and a scaled group.
fn canvas_page(ctx: *Context) @import("canvas.zig").Error!void {
    const Canvas = @import("canvas.zig");
    const unit: f32 = if (ctx.metrics.unit == .cell) 1 else 8 * ctx.metrics.line / 20;
    const drawing = try Canvas.canvas_begin(ctx, @src(), .{
        .tag = "canvas_example",
        .height = .{ .fixed = 18 * unit },
        .label = "Canvas shapes, a clip, a filled sector, and three arcs",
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
    const sector: @import("plot.zig").Arc = .{
        .center = .{ .x = 0, .y = 0 },
        .inner_radius = 1.5,
        .outer_radius = 5.4,
        .sweep = 4.6,
        .pad = 0.4,
    };
    try sector.draw(drawing, .{ .fill = .raised });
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

const ChartExample = struct { data: chart.Data, options: chart.Options };
const SERIES: []const chart.Series = &.{
    .{ .name = "Requests", .y = &.{ 2, 4, 3, 8, 5, 7 } },
    .{ .name = "Retries", .y = &.{ 1, 2, 2, 3, 2, 4 } },
};
const SLICE_NAMES: plot.Scale = .{ .category = &.{ "Active", "Idle", "Queued" } };
const SLICES: chart.Series = .{ .y = &.{ 7, 4, 3 } };

const CHART_EXAMPLES = [_]ChartExample{
    .{ .data = .{ .radar = .{
        .axes = &.{ "Speed", "Quality", "Cost", "Reach", "Uptime" },
        .series = &.{
            .{ .name = "Plan A", .y = &.{ 0.9, 0.7, 0.5, 0.8, 0.6 } },
            .{ .name = "Plan B", .y = &.{ 0.5, 0.9, 0.8, 0.6, 0.9 } },
        },
    } }, .options = .{ .title = "Radar" } },
    .{ .data = .{ .candlestick = &.{
        .{ .x = 1, .open = 2, .high = 5, .low = 1, .close = 4 },
        .{ .x = 2, .open = 4, .high = 7, .low = 2, .close = 3 },
        .{ .x = 3, .open = 3, .high = 8, .low = 2, .close = 6 },
        .{ .x = 4, .open = 6, .high = 9, .low = 5, .close = 8 },
    } }, .options = .{ .title = "Candlestick" } },
    .{ .data = .{ .sankey = .{
        .nodes = &.{
            .{ .name = "Site", .column = 0 },
            .{ .name = "Mail", .column = 0 },
            .{ .name = "Trial", .column = 1 },
            .{ .name = "Buy", .column = 1 },
        },
        .links = &.{
            .{ .source = @fromBackingInt(0), .target = @fromBackingInt(2), .value = 4 },
            .{ .source = @fromBackingInt(0), .target = @fromBackingInt(3), .value = 3 },
            .{ .source = @fromBackingInt(1), .target = @fromBackingInt(2), .value = 2 },
        },
    } }, .options = .{ .title = "Sankey" } },
    .{ .data = .{ .line = SERIES }, .options = .{ .title = "Smooth line", .smooth = true } },
    .{ .data = .{ .area = SERIES }, .options = .{ .title = "Stacked area", .stacked = true } },
    .{ .data = .{ .bar = SERIES }, .options = .{ .title = "Grouped bars" } },
    .{ .data = .{ .bar = SERIES }, .options = .{
        .title = "Horizontal stack",
        .stacked = true,
        .orientation = .horizontal,
    } },
    .{ .data = .{ .scatter = SERIES }, .options = .{
        .title = "Scatter",
        .point_mark = .triangle,
    } },
    .{ .data = .{ .pie = SLICES }, .options = .{ .title = "Pie", .x_scale = SLICE_NAMES } },
    .{ .data = .{ .donut = SLICES }, .options = .{ .title = "Donut", .x_scale = SLICE_NAMES } },
    .{ .data = .{ .sparkline = SERIES }, .options = .{ .tag = "gallery_sparkline" } },
    .{
        .data = .{ .histogram = .{ .values = &.{ 0, 1, 1, 2, 2, 2, 2, 3, 3, 4 } } },
        .options = .{ .title = "Histogram" },
    },
    .{ .data = .{ .heatmap = .{
        .columns = 4,
        .rows = 3,
        .values = &.{ 0, 3, 7, 6, 2, 6, 5, 3, 4, 5, 9, 8 },
    } }, .options = .{ .title = "Heatmap" } },
};

const PLOT_EXAMPLES = [_]ChartExample{
    .{ .data = .{ .line = &.{.{ .y = &.{ 1, 9, 10, 300, 100, 1000 } }} }, .options = .{
        .title = "Logarithmic scale",
        .y_scale = .{ .log = .{ .start = 1, .end = 1000 } },
    } },
    .{ .data = .{ .line = &.{.{
        .x = &.{ 1700000000, 1700000060, 1700000120, 1700000180 },
        .y = &.{ 3, 4, 2, 7 },
    }} }, .options = .{
        .title = "UTC time",
        .x_scale = .{ .time = .{ .start = 1700000000, .end = 1700000180 } },
    } },
    .{ .data = .{ .bar = SERIES }, .options = .{
        .title = "Category bands",
        .x_scale = .{ .category = &.{ "Mon", "Tue", "Wed", "Thu", "Fri", "Sat" } },
    } },
    .{ .data = .{ .line = &.{
        .{ .name = "Coast", .y = &.{ 2, 5, 3, 7 }, .category = @fromBackingInt(0) },
        .{ .name = "Hills", .y = &.{ 3, 3, 6, 4 }, .category = @fromBackingInt(1) },
        .{ .name = "Other", .y = &.{ 1, 3, 4, 6 } },
    } }, .options = .{
        .title = "Category points and colors",
        .x_scale = .{ .point = &.{ "Spring", "Summer", "Autumn", "Winter" } },
        .series_colors = .{
            .category_count = 2,
            .outputs = &.{ .success, .warning },
            .unknown = .muted,
        },
    } },
    .{ .data = .{ .line = &.{
        .{ .name = "North region", .y = &.{ 1, 2, 4 } },
        .{ .name = "South region", .y = &.{ 2, 1, 6 } },
        .{ .name = "East region", .y = &.{ 5, 4, 3 } },
        .{ .name = "West region", .y = &.{ 8, 2, 6 } },
        .{ .name = "Central region", .y = &.{ 6, 5, 4 } },
        .{ .name = "Coastal region", .y = &.{ 2, 7, 6 } },
        .{ .name = "Alpine region", .y = &.{ 4, 1, 2 } },
        .{ .name = "Remote region", .y = &.{ 7, 4, 0 } },
    } }, .options = .{ .title = "Dense legend" } },
};

fn chart_gallery(ctx: *Context, examples: []const ChartExample) Error!void {
    std.debug.assert(examples.len <= CHART_EXAMPLES.len);
    const scroll = @import("scroll.zig");
    const line = ctx.metrics.line;
    const column_width = ctx.text_size(.small, "0000000000000000000000000000000000000000").width;
    const columns: u32 = @intFromFloat(std.math.clamp(
        @floor(ctx.metrics.size.width / (column_width + 2 * ctx.metrics.gap(.md))),
        1,
        3,
    ));
    const total_rows: u32 = @divCeil(@as(u32, @intCast(examples.len)), columns);
    const height = @min(10 * line, @max(2 * line, ctx.metrics.size.height - 5 * line));
    const rows: u16 = @intFromFloat(std.math.clamp(
        @floor((ctx.metrics.size.height - 5 * line) / (height + ctx.metrics.gap(.md))),
        1,
        @as(f32, @floatFromInt(total_rows)),
    ));
    const window = try scroll.scroll_list_begin(ctx, @src(), total_rows, .{
        .rows = rows,
        .row_height = height,
        .gap = .md,
    });
    defer scroll.scroll_list_end(ctx);
    for (window.first..window.end) |row| {
        _ = try component.row_begin(ctx, @src(), .{
            .key = .{ .number = row },
            .width = .grow,
            .height = .{ .fixed = height },
            .gap = .md,
        });
        defer component.row_end(ctx);
        const first = row * columns;
        for (first..@min(examples.len, first + columns)) |index| {
            const example = examples[index];
            var options = example.options;
            options.key = .{ .number = index };
            if (example.data == .sparkline) {
                _ = try component.column_begin(ctx, @src(), .{
                    .key = options.key,
                    .width = .grow,
                    .height = .grow,
                });
                defer component.column_end(ctx);
                _ = try element.label(ctx, @src(), "Sparkline", .{ .role = .bold });
                try gallery_chart(ctx, example.data, options);
            } else {
                options.height = .{ .fixed = height };
                try gallery_chart(ctx, example.data, options);
            }
        }
    }
}

fn gallery_chart(ctx: *Context, data: chart.Data, options: chart.Options) Error!void {
    _ = chart.chart(ctx, @src(), data, options) catch |err| switch (err) {
        error.OutOfMemory => return error.CommandsFull,
        error.InvalidGeometry,
        error.InvalidDomain,
        error.InvalidValue,
        error.InvalidRange,
        error.NoSpaceLeft,
        error.TooManyPoints,
        error.TooManySeries,
        error.InvalidData,
        error.LegendTooLong,
        => unreachable,
        else => |context_error| return context_error,
    };
}

const theme_presets = @import("themes.zig");
const theme_scroll = @import("scroll.zig");
const ColorToken = @import("command.zig").ColorToken;
const THEME_SWATCHES = [_]ColorToken{
    .background, .surface, .text, .accent, .success, .warning, .danger,
};
const WINDOW_PRESETS = window_presets: {
    const ids = std.enums.values(theme_presets.ThemeId);
    var visible: [ids.len - 1]theme_presets.ThemeId = undefined;
    var count: u32 = 0;
    for (ids) |id| {
        if (!theme_presets.listed(id, .window)) continue;
        std.debug.assert(count < visible.len);
        visible[count] = id;
        count += 1;
    }
    std.debug.assert(count == visible.len);
    break :window_presets visible;
};

fn themes_page(kit: *GalleryKit, ctx: *Context) Error!void {
    try kit.themes_preview(ctx);
    _ = try element.label(ctx, @src(), "Canvas, surface, text, accent, success, warning, danger", .{
        .role = .small,
        .color = .muted,
    });
    const line = ctx.metrics.line;
    const gap = ctx.metrics.gap(.md);
    const card_width = ctx.text_size(.ui, "00000000000000000000").width + 3 * gap;
    const columns: u32 = @intFromFloat(std.math.clamp(
        @floor(ctx.metrics.size.width / (card_width + gap)),
        1,
        4,
    ));
    const total_rows = @divCeil(@as(u32, WINDOW_PRESETS.len), columns);
    const row_height = 4 * line + gap;
    const rows: u16 = @intFromFloat(std.math.clamp(
        @floor((ctx.metrics.size.height - 9 * line - 5 * gap) / (row_height + gap)),
        1,
        @as(f32, @floatFromInt(total_rows)),
    ));
    const window = try theme_scroll.scroll_list_begin(ctx, @src(), total_rows, .{
        .rows = rows,
        .row_height = row_height,
        .gap = .md,
    });
    defer theme_scroll.scroll_list_end(ctx);
    std.debug.assert(window.end <= total_rows);
    for (window.first..window.end) |row| {
        _ = try component.row_begin(ctx, @src(), .{
            .key = .{ .number = row },
            .width = .grow,
            .height = .{ .fixed = row_height },
            .gap = .md,
        });
        defer component.row_end(ctx);
        const first = row * columns;
        for (WINDOW_PRESETS[first..@min(WINDOW_PRESETS.len, first + columns)]) |id| {
            try kit.theme_card(ctx, id);
        }
    }
}

fn themes_preview(kit: *GalleryKit, ctx: *Context) Error!void {
    _ = try component.column_begin(ctx, @src(), .{
        .tag = "theme_preview",
        .width = .grow,
        .padding = .sm,
        .gap = .sm,
        .fill = .surface,
        .radius = .card,
    });
    defer component.column_end(ctx);
    _ = try element.label(ctx, @src(), theme_presets.preset(kit.themes_active).name, .{
        .role = .h3,
        .tag = "theme_active",
    });
    _ = try component.row_begin(ctx, @src(), .{ .gap = .md, .align_y = .center });
    defer component.row_end(ctx);
    if (try Button.draw(ctx, @src(), "Advance", .{})) {
        const current = kit.themes_progress;
        kit.themes_progress = if (current >= 1) 0 else @min(1, current + 0.2);
    }
    _ = try Checkbox.new(.none).label("Ready").checked(&kit.themes_checked).show(ctx, @src());
    try Badge.draw(ctx, @src(), "Preview", .{ .tone = .success });
    try progress.progress_bar(ctx, @src(), kit.themes_progress, .{});
}

fn theme_card(kit: *GalleryKit, ctx: *Context, id: theme_presets.ThemeId) Error!void {
    const preset = theme_presets.preset(id);
    _ = try component.column_begin(ctx, @src(), .{
        .key = .{ .number = @backingInt(id) },
        .width = .grow,
        .padding = .sm,
        .gap = .sm,
        .fill = .surface,
        .radius = .card,
    });
    defer component.column_end(ctx);
    if (try Button.draw(ctx, @src(), preset.name, .{
        .tag = theme_presets.id_name(id),
        .on = kit.themes_active == id,
        .full_width = true,
        .size = .compact,
    })) {
        kit.themes_active = id;
        ctx.refresh(@src());
    }
    _ = try component.row_begin(ctx, @src(), .{
        .width = .grow,
        .height = .{ .fixed = ctx.metrics.line },
    });
    defer component.row_end(ctx);
    for (THEME_SWATCHES) |token| {
        const chip_id = try ctx.make_id(@src(), .{ .number = @backingInt(token) });
        const chip = element.box_declaration(ctx, .{
            .width = .grow,
            .height = .grow,
            .fill = .surface,
        });
        // The card has its own colors; the preview theme controls the rest of the frame.
        try ctx.open(chip_id, chip, .{ .fill_override = preset.colors.get(token) });
        ctx.close();
    }
}
fn overlays(kit: *GalleryKit, ctx: *Context) Error!void {
    const dialog = @import("kit/dialog.zig");
    const toast = @import("toast_host.zig");
    _ = try element.box_begin(ctx, @src(), .{ .gap = .sm });
    {
        defer ctx.close();
        if (try Button.draw(ctx, @src(), "Dialog", .{})) kit.overlay_dialog_open = true;
        if (try Button.draw(ctx, @src(), "Resizable dialog", .{})) {
            kit.overlay_resizable_open = true;
        }
        if (try Button.draw(ctx, @src(), "Alert dialog", .{})) kit.overlay_alert_open = true;
        if (try Button.draw(ctx, @src(), "Sheet", .{})) kit.overlay_sheet_open = true;
    }
    try kit.overlay_cards(ctx);
    try kit.overlay_menus(ctx);
    try kit.overlay_notice_buttons(ctx);
    const frame = dialog.Dialog.new().tag("overlay_dialog").title("Edit preferences");
    const modal = try frame.begin(ctx, @src(), &kit.overlay_dialog_open);
    if (modal.card != null) {
        defer frame.end(ctx);
        _ = try element.label(ctx, @src(), "Tab moves between these two buttons.", .{});
        if (try Button.draw(ctx, @src(), "Done", .{ .variant = .primary })) {
            kit.overlay_dialog_open = false;
            ctx.refresh(@src());
        }
        if (try Button.draw(ctx, @src(), "Cancel", .{})) {
            kit.overlay_dialog_open = false;
            ctx.refresh(@src());
        }
    }
    const resizable_frame = dialog.Dialog.new()
        .tag("overlay_resizable")
        .title("Resizable dialog")
        .inset(.md)
        .min_size(.{ .width = 240, .height = 160 })
        .resizable(&kit.overlay_resizable_size);
    const resizable_modal = try resizable_frame.begin(ctx, @src(), &kit.overlay_resizable_open);
    if (resizable_modal.card != null) {
        defer resizable_frame.end(ctx);
        _ = try element.label(ctx, @src(), "Drag the corner or edges to resize.", .{});
        if (try Button.draw(ctx, @src(), "Close", .{})) {
            kit.overlay_resizable_open = false;
            ctx.refresh(@src());
        }
    }
    const alert = try dialog.AlertDialog.new("This cannot be undone.")
        .dialog(dialog.Dialog.new()
            .tag("overlay_alert")
            .title("Discard changes?")
            .close_on_outside_press(false))
        .action("Discard", "")
        .destructive(true)
        .show(ctx, @src(), &kit.overlay_alert_open);
    if (alert == .action) kit.overlay_notice("Changes discarded.", .warning);
    const panel = dialog.Dialog.new()
        .tag("overlay_sheet")
        .title("Inspector")
        .sheet(.{ .edge = .right });
    const sheet = try panel.begin(ctx, @src(), &kit.overlay_sheet_open);
    if (sheet.card != null) {
        defer panel.end(ctx);
        _ = try element.label(ctx, @src(), "A modal panel from the right edge.", .{});
        if (try Button.draw(ctx, @src(), "Close", .{})) {
            kit.overlay_sheet_open = false;
            ctx.refresh(@src());
        }
    }
    const notices = try toast.ToastHost.new().show(ctx, @src(), &kit.overlay_toasts);
    std.debug.assert(notices.closed().len <= toast.TOASTS_MAX);
    for (notices.closed()) |closed| {
        if (closed.cause == .action) kit.overlay_notice("Change undone.", .info);
    }
}

fn overlay_cards(kit: *GalleryKit, ctx: *Context) Error!void {
    const popover = @import("popover.zig");
    _ = try element.box_begin(ctx, @src(), .{ .gap = .lg });
    defer ctx.close();
    const anchor = try element.box_begin(ctx, @src(), .{});
    {
        defer ctx.close();
        if (try Button.draw(ctx, @src(), "Popover", .{})) {
            kit.overlay_popover_open = !kit.overlay_popover_open;
        }
    }
    const card = try popover.Popover.new()
        .tag("overlay_popover")
        .begin(ctx, @src(), anchor, &kit.overlay_popover_open);
    if (card.card != null) {
        defer popover.Popover.end(ctx);
        _ = try element.label(ctx, @src(), "This card follows its anchor.", .{});
    }
    const hover_anchor = try element.label(ctx, @src(), "Hover for a card", .{
        .tag = "overlay_hover_anchor",
        .color = .accent,
        .wrap = .none,
    });
    const hover_open = &kit.overlay_hover_open;
    const hover = try popover.Popover.new()
        .tag("overlay_hover")
        .hover_card(.{})
        .begin(ctx, @src(), hover_anchor, hover_open);
    if (hover.card != null) {
        defer popover.Popover.end(ctx);
        _ = try element.label(ctx, @src(), "Move onto the card to keep it open.", .{});
    }
    const tooltip = @import("tooltip.zig");
    const shortcut_anchor = try element.label(ctx, @src(), "Hover for a shortcut", .{
        .tag = "overlay_shortcut_anchor",
        .color = .accent,
        .wrap = .none,
    });
    const apple = @import("builtin").os.tag == .macos;
    try tooltip.Tooltip.new(shortcut_anchor)
        .text("Copy selection")
        .shortcut(.{ .codepoint = 'c', .mods = .{ .super = apple, .ctrl = !apple } })
        .show(ctx);
}

fn overlay_menus(kit: *GalleryKit, ctx: *Context) Error!void {
    const menu = @import("menu.zig");
    const items: []const menu.Item = &.{
        .{ .label = "Copy", .shortcut = "Ctrl+C" },
        .{ .kind = .separator },
        .{ .label = "Keep open", .kind = .{ .checked = kit.overlay_checked } },
        .{ .label = "View", .kind = .submenu },
        .{ .label = "Compact", .parent = 3, .kind = .{ .radio = kit.overlay_radio == 0 } },
        .{ .label = "Detailed", .parent = 3, .kind = .{ .radio = kit.overlay_radio == 1 } },
        .{ .label = "Unavailable", .disabled = true },
    };
    _ = try element.box_begin(ctx, @src(), .{ .gap = .lg, .align_y = .center });
    defer ctx.close();
    const dropdown = try menu.dropdown_button(
        ctx,
        @src(),
        "Actions",
        &kit.overlay_dropdown_open,
        items,
        .{ .menu = .{ .tag = "overlay_dropdown" }, .trigger_tag = "overlay_dropdown_caret" },
    );
    if (dropdown.picked) |item| kit.overlay_pick(item);
    if (dropdown.fired) kit.overlay_notice("Primary action fired.", .info);
    const target = try element.label(ctx, @src(), "Right-click for a menu", .{
        .tag = "overlay_context_target",
        .color = .accent,
        .wrap = .none,
    });
    const result = try menu.context_menu(ctx, @src(), target, &kit.overlay_context_open, items, .{
        .tag = "overlay_context",
    });
    if (result.picked) |item| kit.overlay_pick(item);
}

fn overlay_pick(kit: *GalleryKit, index: u32) void {
    switch (index) {
        0 => kit.overlay_notice("Copied.", .success),
        2 => kit.overlay_checked = !kit.overlay_checked,
        4 => kit.overlay_radio = 0,
        5 => kit.overlay_radio = 1,
        else => unreachable,
    }
}

fn overlay_notice_buttons(kit: *GalleryKit, ctx: *Context) Error!void {
    _ = try element.box_begin(ctx, @src(), .{ .gap = .sm });
    defer ctx.close();
    if (try Button.draw(ctx, @src(), "Send toast", .{ .tag = "overlay_default_toast" })) {
        kit.overlay_notice("Saved your preferences.", .success);
    }
    if (try Button.draw(ctx, @src(), "Send top toast", .{ .tag = "overlay_placed_toast" })) {
        kit.overlay_push_notice(.{
            .text = "This notice uses its own stack.",
            .placement = .top_center,
        });
    }
}

fn overlay_notice(kit: *GalleryKit, text: []const u8, tone: @import("toast_host.zig").Tone) void {
    kit.overlay_push_notice(.{
        .text = text,
        .tone = tone,
        .action = if (tone == .success) "Undo" else null,
    });
}

fn overlay_push_notice(kit: *GalleryKit, notice: @import("toast_host.zig").Notice) void {
    _ = kit.overlay_toasts.push(notice) catch |err| switch (err) {
        error.ToastsFull, error.ToastIdsExhausted => return,
        error.TextTooLong => unreachable,
    };
}

const chat_scroll = @import("message_scroller.zig");
const chat_text = @import("text_view.zig");
const ChatError = chat_scroll.Error || chat_text.Error;
const CHAT_ROWS_MAX = 40;

const ChatRows = struct {
    model: chat_scroll.Model = .{ .key = key, .measure = measure },
    line: f32,

    fn key(model: *chat_scroll.Model, row: u32) @import("measured_list.zig").RowKey {
        const rows: *ChatRows = @fieldParentPtr("model", model);
        return .{
            .view_id = @fromBackingInt(1),
            .row_id = row,
            .generation = @bitCast(@as(f64, rows.line)),
        };
    }

    fn measure(model: *chat_scroll.Model, row: u32, _: f32) f32 {
        const rows: *ChatRows = @fieldParentPtr("model", model);
        return rows.line * if (row % 2 == 0) @as(f32, 5) else 6;
    }
};

fn chat(kit: *GalleryKit, ctx: *Context) ChatError!void {
    const line = ctx.metrics.line;
    const width = @max(1, ctx.metrics.size.width - 2 * ctx.metrics.gap(.md));
    const height = @max(line * 2, @min(line * 15, ctx.metrics.size.height - line * 10));
    if (try Button.draw(ctx, @src(), "Add message", .{
        .icon = .plus,
        .size = .medium,
        .disabled = kit.chat_count == CHAT_ROWS_MAX,
    })) kit.chat_count += 1;
    var rows: ChatRows = .{ .line = line };
    {
        const view = try chat_scroll.message_scroller_begin(
            ctx,
            @src(),
            &kit.chat_cache,
            &rows.model,
            kit.chat_count,
            .{ .tag = "chat_scroller", .jump_tag = "chat_jump", .width = width, .height = height },
        );
        defer chat_scroll.message_scroller_end(ctx);
        std.debug.assert(view.end - view.first <= chat_scroll.WINDOW_ROWS_MAX);
        for (view.first..view.end) |index| {
            const row: u32 = @intCast(index);
            try chat_row(ctx, row, view.row_height(row), width);
        }
    }
    try kit.chat_text_examples(ctx, width);
    try kit.chat_stream_example(ctx, width);
    _ = try component.row_begin(ctx, @src(), .{ .gap = .md, .width = .grow });
    defer component.row_end(ctx);
    _ = try @import("image.zig").image(ctx, @src(), .{ .tag = "chat_image", .alt = "Preview" });
    if (kit.chat_attachment) {
        const result = try @import("attachment.zig").attachment(ctx, @src(), "notes.txt", .{
            .tag = "chat_attachment",
            .size = 4096,
            .state = .{ .uploading = 0.6 },
            .removable = true,
            .variant = .card,
            .width = .{ .fixed = 11 * ctx.metrics.line },
        });
        if (result.removed) kit.chat_attachment = false;
    }
}

fn chat_text_examples(kit: *GalleryKit, ctx: *Context, width: f32) ChatError!void {
    const line = ctx.metrics.line;
    const gap = ctx.metrics.gap(.md);
    const direction: element.Direction = if (width >= 31 * line + gap) .row else .column;
    _ = try element.box_begin(ctx, @src(), .{ .direction = direction, .gap = .md });
    defer element.box_end(ctx);
    try chat_code_example(ctx, width);
    try kit.chat_selection_example(ctx, width);
}

fn chat_selection_example(kit: *GalleryKit, ctx: *Context, width: f32) ChatError!void {
    const guide_end = "Café guide".len;
    const tail = "Café guide can wrap across two lines.";
    const text: chat_text.Inline = .{
        .text = tail,
        .spans = &.{
            .{ .start = 0, .end = "Café".len, .style = .strong },
            .{
                .start = "Café ".len,
                .end = guide_end,
                .style = .{ .link = "https://example.test/guide" },
            },
        },
        .highlights = &.{.{ .start = "Café guide ".len, .end = "Café guide can".len }},
    };
    const blocks: []const chat_text.Block = &.{.{ .paragraph = text }};
    _ = try chat_text.text_view_selectable(ctx, @src(), blocks, &kit.chat_selection, .{
        .tag = "chat_selection",
        .width = @min(width, 9 * ctx.metrics.line),
    });
}

const CHAT_COPY_COMMAND: chat_text.CodeAction = @fromBackingInt(0);
const CHAT_BUILD_RESULT: chat_text.CustomId = @fromBackingInt(0);
const CHAT_RENDERER: chat_text.CustomRenderer = .{ .draw = chat_build_result };
const CHAT_BLOCK_PARSERS: []const chat_text.BlockParser = &.{chat_parse_build_result};
const ChatFence = enum { @"build-result" };

fn chat_parse_build_result(block: chat_text.Block) ?chat_text.CustomBlock {
    if (block != .code) return null;
    const code = block.code;
    const fence = std.meta.stringToEnum(ChatFence, code.language) orelse return null;
    return switch (fence) {
        .@"build-result" => .{ .id = CHAT_BUILD_RESULT, .lines = 2, .fallback = code.text },
    };
}

fn chat_code_example(ctx: *Context, width: f32) ChatError!void {
    const code = "zig build check";
    const card_width = @min(width, 22 * ctx.metrics.line);
    _ = try element.box_begin(ctx, @src(), .{
        .tag = "chat_command_card",
        .direction = .column,
        .width = .{ .fixed = card_width },
        .fill = .raised,
        .border = .hairline,
        .overlay_border = true,
        .radius = .inner,
    });
    defer element.box_end(ctx);
    const command_block = try chat_text.parse_block(
        .{ .code = .{ .text = code } },
        CHAT_BLOCK_PARSERS,
    );
    const result_block = try chat_text.parse_block(.{ .code = .{
        .language = "build-result",
        .text = "Build check passed",
    } }, CHAT_BLOCK_PARSERS);
    const result = try chat_text.text_view(ctx, @src(), &.{ command_block, result_block }, .{
        .width = card_width,
        .code_actions = chat_code_actions,
        .custom_renderer = &CHAT_RENDERER,
    });
    if (result.code_action) |activation| {
        if (activation.action == CHAT_COPY_COMMAND) try ctx.copy(code);
    }
}

fn chat_stream_example(kit: *GalleryKit, ctx: *Context, width: f32) ChatError!void {
    _ = try component.row_begin(ctx, @src(), .{ .gap = .sm, .align_y = .center });
    defer component.row_end(ctx);
    if (try Button.draw(ctx, @src(), "Replay fade", .{ .size = .compact })) {
        kit.chat_fade_since_ms = ctx.now_ms;
    }
    const prefix = "Receiving: ";
    const fade: ?chat_text.StreamFade = if (kit.chat_fade_since_ms) |since|
        .{ .start = prefix.len, .since_ms = since, .duration_ms = 420 }
    else
        null;
    _ = try chat_text.text_view(ctx, @src(), &.{.{ .paragraph = .{
        .text = prefix ++ "Build logs arrived.",
        .stream_fade = fade,
    } }}, .{ .width = @min(width * 0.6, 20 * ctx.metrics.line) });
}

fn chat_build_result(
    _: *const chat_text.CustomRenderer,
    ctx: *Context,
    block: chat_text.CustomBlock,
    slot: chat_text.CustomSlot,
) Error!void {
    std.debug.assert(block.id == CHAT_BUILD_RESULT);
    _ = try component.row_begin(ctx, @src(), .{
        .height = .{ .fixed = slot.height },
        .padding_x = .sm,
        .align_y = .center,
        .gap = .sm,
    });
    defer component.row_end(ctx);
    try Badge.draw(ctx, @src(), "Success", .{ .tone = .success, .disabled = slot.disabled });
    _ = try element.label(ctx, @src(), block.fallback, .{ .color = .muted, .wrap = .none });
}

fn chat_code_actions(
    ctx: *Context,
    _: chat_text.Code,
    options: chat_text.CodeActionOptions,
) Error!?chat_text.CodeAction {
    if (try Button.draw(ctx, @src(), "Copy command", .{
        .tag = "chat_copy_command",
        .variant = .subtle,
        .size = .compact,
        .icon = .copy,
        .disabled = options.disabled,
        .tab_index = options.tab_index,
    })) return CHAT_COPY_COMMAND;
    return null;
}

fn chat_row(ctx: *Context, row: u32, height: f32, width: f32) ChatError!void {
    const message = @import("message.zig");
    const bubble = @import("bubble.zig");
    const user = row % 2 == 0;
    const side: bubble.Side = if (user) .user else .assistant;
    const body = if (user) "Check the upload, please." else "The upload is in progress.";
    _ = try component.column_begin(ctx, @src(), .{
        .key = .{ .number = row },
        .width = .grow,
        .height = .{ .fixed = height },
    });
    defer component.column_end(ctx);
    const frame = try message.message_begin(ctx, @src(), .{
        .author = if (user) "You" else "Assistant",
        .time = "09:42",
        .side = side,
        .avatar_width = if (user) null else ctx.metrics.line,
        .status = if (user) .sent else .none,
        .actions = &.{.{ .label = "Copy", .icon = .copy }},
    });
    if (frame.avatar) _ = try element.label(ctx, @src(), "A", .{ .role = .bold });
    try message.message_body(ctx, frame);
    const bubble_frame = try bubble.bubble_begin(ctx, @src(), .{
        .side = side,
        .variant = if (user) .filled else .ghost,
    });
    const view_width = @max(1, @min(width * 0.7, 18 * ctx.metrics.line));
    _ = try chat_text.text_view(ctx, @src(), &.{.{ .paragraph = .{ .text = body } }}, .{
        .width = view_width,
        .clamp_lines = 1,
    });
    if (!user) try @import("marker.zig").marker(ctx, @src(), "Uploading", .{ .tone = .accent });
    try bubble.bubble_end(ctx, bubble_frame);
    if (try message.message_end(ctx, frame) != null) try ctx.copy(body);
}
fn content_page(kit: *GalleryKit, ctx: *Context) Error!void {
    const shimmer = @import("shimmer.zig");
    const skeleton = @import("skeleton.zig");
    const descriptions = @import("description_list.zig");
    const toggle = @import("toggle.zig");
    const EmptyState = @import("kit/empty_state.zig");

    _ = try element.box_begin(ctx, @src(), .{ .gap = .md, .align_y = .center });
    try skeleton.skeleton(ctx, @src(), .{ .circle = 2 }, .{});
    try skeleton.skeleton(ctx, @src(), .{ .lines = .{ .count = 2, .width = 7 } }, .{});
    try skeleton.skeleton(ctx, @src(), .{ .block = .{ .width = 2, .height = 2 } }, .{});
    try shimmer.shimmer_text(ctx, @src(), "Loading preview", .{});
    ctx.close();

    try descriptions.description_list(ctx, @src(), &.{
        .{ .label = "Project", .value = "ymui" },
        .{ .label = "Build", .value = "wave 4b", .copy = .{ .tag = "content_copy" } },
    }, .{});
    var query: text_input.TextBuffer = .init(&kit.content_search);
    query.len = kit.content_query_len;
    _ = try InputGroup.new(.none).value(&query).search()
        .input(Input.new(.none).tag("content_search").placeholder("Search content"))
        .clear_tag("content_clear").show(ctx, @src());
    kit.content_query_len = query.len;
    try kit.content_form(ctx);
    try kit.content_addons(ctx);
    try content_labels(ctx);

    _ = try element.box_begin(ctx, @src(), .{ .gap = .md, .align_y = .center });
    _ = try toggle.toggle_button(ctx, @src(), .{ .text = "Pinned" }, &kit.content_toggle, .{
        .tag = "content_toggle",
    });
    _ = try toggle.toggle_group(ctx, @src(), &kit.content_modes, &.{
        .{ .face = .{ .text = "List" } },
        .{ .face = .{ .text = "Grid" } },
    }, .{});
    if (kit.content_tag and (try Tag.draw(ctx, @src(), "Zig", .{
        .tone = .accent,
        .remove_tag = "content_remove",
        .remove_label = "Remove Zig",
    })).removed) {
        kit.content_tag = false;
        ctx.refresh(@src());
    }
    ctx.close();
    if (try EmptyState.new("No results")
        .description("No matching items. Try another search.")
        .action("Restore tag")
        .action_tag("content_restore")
        .show(ctx, @src()))
    {
        kit.content_tag = true;
        ctx.refresh(@src());
    }
    _ = try EmptyState.new("No workers")
        .variant(.compact)
        .tag("content_empty_compact")
        .description("Compact variant for menus and inline lists.")
        .show(ctx, @src());
}

fn content_form(kit: *GalleryKit, ctx: *Context) Error!void {
    const Form = @import("form.zig");
    var name: text_input.TextBuffer = .init(&kit.content_entry);
    name.len = kit.content_name_len;
    var form = try Form.new(.none).label_width(7 * ctx.metrics.line).begin(ctx, @src());
    const invalid = name.len == 0;
    const row = try form.field_begin(ctx, @src(), @import("field.zig").new(.none)
        .label("Path").required(true).error_text(if (invalid) "Enter a path" else ""));
    const result = try InputGroup.new(.none).value(&name).prefix(.{ .text = "/" })
        .input(Input.new(.none).tag("content_path").invalid(row.invalid)).show(ctx, @src());
    kit.content_name_len = name.len;
    form.field_end(ctx, @src(), .{ .id = result.input.id, .submitted = result.input.submitted });
    if (try form.end(ctx, @src(), .{ .tag = "content_submit" })) {
        kit.content_saved = true;
        ctx.refresh(@src());
    }
    if (kit.content_saved) _ = try element.label(ctx, @src(), "Saved", .{ .color = .success });
}

const InputGroup = @import("input_group.zig");
const ContentAddon = enum { count, choices, submit };

fn content_labels(ctx: *Context) Error!void {
    const labels = @import("styled_label.zig");
    const pixel = ctx.metrics.unit == .pixel;
    const width = if (pixel) 12 * ctx.metrics.line else 48;
    _ = try element.label(ctx, @src(), "Styled labels", .{ .role = .bold });
    const samples = [_]struct { name: []const u8, options: labels.Options }{
        .{ .name = "Café group", .options = .{
            .secondary = "public workspace",
            .matches = &.{.{ .start = 0, .end = "Café".len }},
        } },
        .{ .name = "Token", .options = .{ .secondary = "sample", .masked = true } },
        .{ .name = "A long name can wrap onto a second line.", .options = .{
            .secondary = "End note",
            .layout = .{ .wrap = width },
        } },
        .{ .name = "This name is too long for one row", .options = .{
            .layout = .{ .truncate = width / 2 },
        } },
    };
    for (samples, 0..) |sample, index| {
        var options = sample.options;
        options.key = .{ .number = index };
        // The smaller role separates secondary text without using low-contrast ink.
        options.secondary_color = .text;
        _ = labels.label(ctx, @src(), sample.name, options) catch |err| switch (err) {
            // The gallery uses fixed examples within the label limits.
            error.InvalidText, error.InvalidRange, error.InvalidWidth => unreachable,
            error.LabelLimit => unreachable,
            else => |remaining| return remaining,
        };
    }
}

fn content_addons(kit: *GalleryKit, ctx: *Context) Error!void {
    _ = try element.label(ctx, @src(), "Input add-ons", .{});
    var value: text_input.TextBuffer = .{
        .bytes = &kit.content_addon_value,
        .len = kit.content_addon_length,
    };
    const pixel = ctx.metrics.unit == .pixel;
    const result = try InputGroup.new(.none).value(&value).tag("content_addons").width(.fit)
        .input(Input.new(.none).tag("content_addon_value").label("Example ID").placeholder("ID")
            .width(.fit)
            .height(if (pixel) .{ .fixed = ctx.metrics.control_height(.medium) } else null)
            .clear_button(true))
        .prefixes(&.{ .{ .icon = .folder }, .{ .text = "ID" } })
        .suffixes(&.{
            .{ .custom = content_addon_counter },
            .{ .custom = content_addon_menu },
            .{ .button = .{
                .face = .{ .icon = .{ .glyph = .check, .label = "Submit ID" } },
                .tag = "content_addon_submit",
                .size = .medium,
                .variant = .secondary,
            } },
        }).show(ctx, @src());
    if (result.suffix_actions.isSet(@backingInt(ContentAddon.choices))) {
        value.set("oxo") catch unreachable; // The gallery buffer has room for the example.
        ctx.refresh(@src());
    }
    kit.content_addon_length = value.len;
    if (result.input.changed) kit.content_addon_submitted = false;
    if (result.input.submitted or result.suffix_actions.isSet(@backingInt(ContentAddon.submit))) {
        kit.content_addon_submitted = true;
        ctx.refresh(@src());
    }
    if (kit.content_addon_submitted) _ = try element.label(ctx, @src(), "ID saved", .{});
}

fn content_addon_counter(ctx: *Context, state: InputGroup.AddonState) Error!bool {
    var bytes: [10]u8 = undefined;
    const count = std.unicode.utf8CountCodepoints(state.value) catch state.value.len;
    // The gallery buffer limits the counter to two decimal digits.
    const label = std.mem.print(&bytes, "{d} chars", .{count}) catch unreachable;
    _ = try element.label(ctx, @src(), label, .{ .role = .small, .wrap = .none });
    return false;
}

fn content_addon_menu(ctx: *Context, state: InputGroup.AddonState) Error!bool {
    const menu = @import("menu.zig");
    const open = try ctx.state(bool, state.anchor, 0, false);
    if (try IconButton.button(ctx, @src(), .chevron_down, .{
        .tag = "content_addon_menu",
        .accessible_label = "ID options",
        .variant = .secondary,
        .size = .medium,
        .disabled = state.disabled,
        .tab_index = state.tab_index,
    })) open.* = !open.*;
    if (state.disabled) open.* = false;
    const result = try menu.menu(ctx, @src(), state.anchor, open, &.{.{
        .label = "Use sample ID",
        .tag = "content_addon_sample",
    }}, .{ .disabled = state.disabled, .tab_index = state.tab_index });
    return result.picked != null;
}

const Tabs = @import("kit/tabs.zig");
const Collapsible = @import("kit/collapsible.zig");
const Card = @import("kit/card.zig");
const structure_alert = @import("alert.zig");
const structure_scroll = @import("scroll_area.zig");
const structure_split = @import("split.zig");

fn structure(kit: *GalleryKit, ctx: *Context) Error!void {
    _ = try component.row_begin(ctx, @src(), .{ .width = .grow, .gap = .lg });
    defer component.row_end(ctx);
    {
        _ = try component.column_begin(ctx, @src(), .{ .width = .grow, .gap = .md });
        defer component.column_end(ctx);
        try kit.structure_tabs_section(ctx);
        try kit.structure_disclosure_section(ctx);
        const fired = try Card.new().title("Clickable card").tag("structure_card")
            .clickable(true).variant(.elevated).begin(ctx, @src());
        if (fired) kit.structure_card_on = !kit.structure_card_on;
        const card_text = if (kit.structure_card_on) "Pinned" else "Not pinned";
        _ = try element.label(ctx, @src(), card_text, .{});
        try Card.footer_begin(ctx, @src(), .{});
        _ = try element.label(ctx, @src(), "Enter or click to pin.", .{ .role = .small });
        Card.footer_end(ctx);
        Card.end(ctx);
    }
    {
        _ = try component.column_begin(ctx, @src(), .{ .width = .grow, .gap = .md });
        defer component.column_end(ctx);
        if (kit.structure_alert_open) {
            const saved = kit.structure_alert_saved;
            const response = try structure_alert.Alert.new(if (saved) .success else .warning)
                .title(if (saved) "Saved" else "Unsaved changes")
                .description(if (saved) "The document is up to date." else "Save your edits.")
                .action(if (saved) "" else "Save", "")
                .dismissable("")
                .tag("structure_alert")
                .show(ctx, @src());
            if (response.action) kit.structure_alert_saved = true;
            if (response.closed) kit.structure_alert_open = false;
            if (response.action or response.closed) ctx.refresh(@src());
        }
        try kit.structure_panes(ctx);
    }
}

fn structure_tab_folder(ctx: *Context, slot: Tabs.SlotContext) Error!void {
    const icon: @import("command.zig").Icon = .folder;
    _ = try element.label(ctx, @src(), icon.glyph(), .{
        .color = slot.color,
        .icon = icon,
        .icon_size = .small,
        .wrap = .none,
    });
}

fn structure_tab_changes(ctx: *Context, slot: Tabs.SlotContext) Error!void {
    const pixel = ctx.metrics.unit == .pixel;
    _ = try element.box_begin(ctx, @src(), .{
        .width = .grow,
        .align_x = .center,
        .fill = if (pixel) .selection else .none,
        .radius = .pill,
    });
    defer ctx.close();
    _ = try element.label(ctx, @src(), "3", .{
        .role = .small,
        .color = slot.color,
        .wrap = .none,
    });
}

fn structure_tabs_section(kit: *GalleryKit, ctx: *Context) Error!void {
    const names = [_][]const u8{ "Overview", "Notes", "Activity", "Draft" };
    std.debug.assert(kit.structure_tabs_count <= names.len);
    const count = kit.structure_tabs_count;
    const pixel = ctx.metrics.unit == .pixel;
    const scale = ctx.metrics.line / 20;
    const folder: Tabs.Slot = .{
        .width = if (pixel) 12 * scale else 1,
        .draw = structure_tab_folder,
    };
    const changes: Tabs.Slot = .{
        .width = if (pixel) 18 * scale else 1,
        .draw = structure_tab_changes,
    };
    const content = [_]Tabs.Content{
        .{ .prefix = folder },                    .{}, .{ .suffix = changes },
        .{ .prefix = folder, .suffix = changes },
    };
    const menu = @import("menu.zig");
    const activity = [_]menu.Item{structure_pin_item(kit.structure_pinned[2])};
    const draft = [_]menu.Item{structure_pin_item(kit.structure_pinned[3])};
    const menus = [_][]const menu.Item{ &.{}, &.{}, &activity, &draft };
    const response = try Tabs.new(&kit.structure_tab, names[0..count])
        .tag("structure_tabs")
        .disabled_items((&[_]bool{ false, true, false, false })[0..count])
        .closable_items((&[_]bool{ false, false, false, true })[0..count])
        .content(content[0..count])
        .menus(menus[0..count])
        .show(ctx, @src());
    if (response.menu_pick) |pick| {
        kit.structure_pinned[pick.tab] = !kit.structure_pinned[pick.tab];
        ctx.refresh(@src());
    }
    if (response.closed != null) {
        kit.structure_tabs_count = 3;
        kit.structure_tab = @min(kit.structure_tab, 2);
        ctx.refresh(@src());
    }
    for (names[0..kit.structure_tabs_count], 0..) |name, index| {
        if (try Tabs.panel_begin(ctx, @src(), kit.structure_tab, @intCast(index), .{
            .accessible_label = name,
            .tag = "structure_panel",
        })) {
            _ = try element.label(ctx, @src(), name, .{ .role = .bold });
            Tabs.panel_end(ctx);
        }
    }
    const hint = if (kit.structure_pinned[2] and kit.structure_pinned[3] and count == 4)
        "Activity and Draft are pinned."
    else if (kit.structure_pinned[2])
        "Activity is pinned."
    else if (kit.structure_pinned[3] and count == 4)
        "Draft is pinned."
    else
        "Right-click Activity for tab actions.";
    _ = try element.label(ctx, @src(), hint, .{ .role = .small, .color = .muted });
    _ = try Tabs.new(&kit.structure_pill, &.{ "Day", "Week" })
        .variant(.pill)
        .tag("structure_pills")
        .show(ctx, @src());
}

fn structure_pin_item(pinned: bool) @import("menu.zig").Item {
    return .{ .label = if (pinned) "Unpin tab" else "Pin tab" };
}

fn structure_disclosure_section(kit: *GalleryKit, ctx: *Context) Error!void {
    const details = try Collapsible.new("Details", &kit.structure_open)
        .tag("structure_disclosure").motion(.reveal).begin(ctx, @src());
    if (details.open) {
        _ = try element.label(ctx, @src(), "Extra details go here.", .{});
        Collapsible.end(ctx);
    }
    const flags = &kit.structure_accordion;
    const group = try Collapsible.accordion(flags).bordered(true).tag("structure_accordion")
        .motion(.reveal).begin(ctx, @src());
    const titles = [_][]const u8{ "Local files", "Shared files" };
    for (titles, flags.*, 0..) |title, open, index| {
        if (try group.item(ctx, @src(), @intCast(index), title, open, "")) {
            _ = try element.label(ctx, @src(), "No files yet.", .{});
            Collapsible.end(ctx);
        }
    }
    Collapsible.Accordion.end(ctx);
}

fn structure_panes(kit: *GalleryKit, ctx: *Context) Error!void {
    const line = ctx.metrics.line;
    _ = try Card.new().variant(.group).title("Scroll in two directions").begin(ctx, @src());
    _ = try structure_scroll.scroll_area_begin(ctx, @src(), .{
        .tag = "structure_scroll",
        .height = .{ .fixed = 5 * line },
        .content_size = .{
            .width = if (ctx.metrics.unit == .pixel) 45 * line else 80,
            .height = 9 * line,
        },
    });
    for (0..9) |index| {
        _ = try element.label(ctx, @src(), "<   Pan to see the far edge of this content   >", .{
            .key = .{ .number = index },
            .wrap = .none,
        });
    }
    structure_scroll.scroll_area_end(ctx);
    Card.end(ctx);
    const panes = try structure_split.split_begin(ctx, @src(), &kit.structure_ratio, .{
        .tag = "structure_split",
        .divider_tag = "structure_divider",
        .first_tag = "structure_first_pane",
        .second_tag = "structure_second_pane",
        .height = .{ .fixed = 4 * line },
        .first_min = 2 * line,
        .second_min = 2 * line,
    });
    try structure_pane_title(ctx, "First pane");
    try structure_split.split_next(ctx, panes);
    try structure_pane_title(ctx, "Second pane");
    structure_split.split_end(ctx);
}

fn structure_pane_title(ctx: *Context, title: []const u8) Error!void {
    _ = try element.box_begin(ctx, @src(), .{ .width = .grow, .padding_left = .md });
    defer ctx.close();
    _ = try element.label(ctx, @src(), title, .{});
}

fn images_page(kit: *GalleryKit, ctx: *Context) Error!void {
    const images = @import("image.zig");
    const rows = [2][2]images.Fit{ .{ .contain, .cover }, .{ .fill, .none } };
    for (rows, 0..) |fits, row| {
        _ = try component.row_begin(ctx, @src(), .{ .key = .{ .number = row }, .gap = .md });
        defer component.row_end(ctx);
        for (fits, 0..) |fit, column| {
            _ = try component.column_begin(ctx, @src(), .{ .key = .{ .number = column } });
            defer component.column_end(ctx);
            _ = try element.label(ctx, @src(), @tagName(fit), .{});
            _ = try images.image(ctx, @src(), .{
                .source = kit.image_source,
                .source_size = kit.image_size,
                .fit = fit,
                .alt = "Color bands",
                .width = ctx.metrics.line * 7,
                .height = ctx.metrics.line * 4,
            });
        }
    }
    _ = try images.image(ctx, @src(), .{ .loading = true });
    _ = try images.image(ctx, @src(), .{ .alt = "No preview" });
    _ = try element.label(ctx, @src(), "Round photo", .{ .role = .h3 });
    try @import("avatar.zig").avatar(ctx, @src(), .{
        .initials = "CB",
        .name = "Color bands",
        .photo = kit.image_source,
        .photo_size = kit.image_size,
    }, .{ .size = .lg, .tag = "round-photo" });
    try kit.image_attachments(ctx);
}

const attachments = @import("attachment.zig");

fn image_attachments(kit: *const GalleryKit, ctx: *Context) Error!void {
    _ = try element.label(ctx, @src(), "Attachments", .{ .role = .h3 });
    _ = try component.row_begin(ctx, @src(), .{ .gap = .md });
    defer component.row_end(ctx);
    _ = try attachments.attachment(ctx, @src(), "color-bands.png", .{
        .tag = "image_attachment",
        .kind = .image,
        .description = "120 × 60 px",
        .variant = .card,
        .openable = true,
        .removable = true,
        .preview = if (kit.image_source) |source| .{
            .source = source,
            .source_size = kit.image_size,
            .alt = "Color bands",
        } else null,
        .content = .{ .draw = attachment_caption, .align_x = .center },
    });
    _ = try attachments.attachment(ctx, @src(), "notes.txt", .{
        .tag = "failed_attachment",
        .state = .failed,
        .variant = .card,
        .removable = true,
    });
    _ = try attachments.attachment(ctx, @src(), "recording.wav", .{
        .kind = .audio,
        .state = .{ .uploading = 0.65 },
        .width = .{ .fixed = 9 * ctx.metrics.line },
    });
}

fn attachment_caption(ctx: *Context, state: attachments.ContentState) Error!void {
    _ = try element.label(ctx, @src(), "Preview", .{
        .role = .small,
        .color = state.color,
        .mods = .{ .bold = true },
    });
}

fn data_page(kit: *GalleryKit, ctx: *Context) Error!void {
    {
        _ = try component.row_begin(ctx, @src(), .{ .width = .grow, .gap = .lg });
        defer component.row_end(ctx);
        try kit.data_list(ctx);
        try kit.data_tree(ctx);
    }
    try kit.data_grid(ctx);
    try kit.data_commands(ctx);
}

fn data_list(kit: *GalleryKit, ctx: *Context) Error!void {
    const lists = @import("list.zig");
    const rows: []const lists.Row = &.{
        .{ .kind = .section, .label = "Navigation" },
        .{ .label = "Files", .actions = &.{
            .{
                .label = if (kit.data_files_pinned) "Unpin" else "Pin",
                .tag = "data_files_pin",
            },
            .{ .label = "Copy", .tag = "data_files_copy" },
        } },
        .{ .label = "Search" },
        .{ .label = "History", .disabled = true },
        .{ .kind = .section, .label = "Actions" },
        .{ .label = "Open" },
        .{ .label = "Save" },
        .{ .label = "Close" },
    };
    const options: lists.Options = .{
        .tag = "data_list",
        .rows = 4,
        .mode = .multiple,
        .sticky_headers = true,
    };
    const selection = &kit.data_list_selection;
    const window = lists.list_begin(ctx, @src(), rows, selection, options) catch |err| switch (err) {
        error.WindowFull, error.CacheFull, error.InvalidWidth, error.InvalidHeight => unreachable,
        else => |context_error| return context_error,
    };
    defer lists.list_end(ctx);
    for (window.first..window.end) |index| {
        const slot = try lists.row_begin(ctx, &window, rows, @intCast(index), selection, options);
        defer lists.row_end(ctx);
        const row = rows[index];
        if (row.kind != .item) continue;
        if (row.actions.len == 0) {
            _ = try element.label(ctx, @src(), row.label, .{ .color = slot.color });
            continue;
        }
        {
            _ = try element.box_begin(ctx, @src(), .{ .width = .grow, .clip_x = true });
            defer ctx.close();
            _ = try element.label(ctx, @src(), row.label, .{ .color = slot.color });
        }
        try lists.row_actions(ctx, row, slot);
        if (slot.action) |action| switch (action) {
            0 => {
                kit.data_files_pinned = !kit.data_files_pinned;
                ctx.refresh(@src());
            },
            1 => try ctx.copy(row.label),
            else => unreachable,
        };
    }
}
fn data_tree(kit: *GalleryKit, ctx: *Context) Error!void {
    const trees = @import("tree.zig");
    const nodes = [_]trees.Node{
        .{ .label = "Sources" },
        .{ .label = "Interface", .parent = 0, .depth = 1 },
        .{ .label = "Tests", .parent = 0, .depth = 1 },
        .{ .label = "Assets", .lazy_children = if (kit.data_tree_loaded) 0 else 3 },
        .{ .label = "Icons", .parent = 3, .depth = 1 },
        .{ .label = "Fonts", .parent = 3, .depth = 1 },
        .{ .label = "Photos", .parent = 3, .depth = 1 },
    };
    const count: usize = if (kit.data_tree_loaded) nodes.len else 4;
    _ = try element.label(ctx, @src(), "Select a range with Shift", .{
        .role = .small,
        .color = .muted,
    });
    const result = trees.tree(ctx, @src(), nodes[0..count], &kit.data_tree_state, .{
        .tag = "data_tree",
        .rows = 5,
        .mode = .multiple,
    }) catch |err| switch (err) {
        error.InvalidTree, error.TooManyNodes => unreachable,
        else => |context_error| return context_error,
    };
    if (result.load != null) {
        kit.data_tree_loaded = true;
        ctx.refresh(@src());
    }
}

fn data_grid(kit: *GalleryKit, ctx: *Context) Error!void {
    const DataTable = @import("data_table.zig");
    const name: DataTable.Column = .{
        .heading = "Name",
        .sort_tag = "data_sort",
        .resize_tag = "data_resize",
        .move_tag = "data_move_name",
    };
    const count: DataTable.Column = .{
        .heading = "Count",
        .sortable = false,
        .alignment = .right,
        .move_tag = "data_move_count",
    };
    const columns: [2]DataTable.Column = if (kit.data_columns_reversed) .{ count, name } else .{
        name, count,
    };
    _ = try element.label(ctx, @src(), "Select a cell or drag ⋮ to move a column", .{
        .role = .small,
        .color = .muted,
    });
    const ascending: []const @import("list.zig").Row = &.{
        .{ .label = "Amber" }, .{ .label = "Jade" }, .{ .label = "Quartz" },
    };
    const descending: []const @import("list.zig").Row = &.{
        .{ .label = "Quartz" }, .{ .label = "Jade" }, .{ .label = "Amber" },
    };
    const reverse = if (kit.data_sort) |sort| sort.direction == .descending else false;
    const rows = if (reverse) descending else ascending;
    const counts = [_][]const u8{ "12", "5", "48" };
    var grid: DataTable = undefined;
    try DataTable.data_table_begin(ctx, @src(), &grid, &columns, rows, &kit.data_table_state, .{
        .tag = "data_grid",
        .visible_rows = 3,
        .sort = kit.data_sort,
        .selection_mode = .cell,
        .movable_columns = true,
    });
    for (grid.first..grid.end) |index| {
        try grid.row_begin(ctx, rows, @intCast(index), &kit.data_table_state);
        defer grid.row_end(ctx);
        const value = counts[if (reverse) counts.len - 1 - index else index];
        const label = rows[index].label;
        try grid.cell(ctx, if (kit.data_columns_reversed) value else label, .{});
        try grid.cell(ctx, if (kit.data_columns_reversed) label else value, .{});
    }
    const result = try grid.data_table_end(ctx);
    if (result.sort) |sort| {
        kit.data_sort = sort;
        kit.data_table_state.selected_cell = null;
    }
    if (result.moved) |move| {
        kit.data_columns_reversed = !kit.data_columns_reversed;
        kit.data_table_state.move_column(move);
        if (kit.data_sort) |*sort| {
            const column: DataTable.ColumnIndex = @fromBackingInt(sort.column);
            sort.column = @backingInt(move.remap(column));
        }
    }
}

fn data_commands(kit: *GalleryKit, ctx: *Context) Error!void {
    const palette = @import("command_palette.zig");
    const commands: []const palette.Command = &.{
        .{ .label = "Open", .group = 0, .shortcut = "Ctrl+O" },
        .{ .label = "Save", .group = 0, .shortcut = "Ctrl+S" },
        .{ .label = "Preferences", .group = 1, .kind = .level },
        .{ .label = "Theme", .parent = 2 },
    };
    if (try Button.draw(ctx, @src(), "Open command palette", .{ .tag = "data_commands" })) {
        kit.data_palette_open = true;
    }
    if (kit.data_command) |index| {
        _ = try element.label(ctx, @src(), commands[index].label, .{ .color = .muted });
    }
    const result = try palette.command_palette(
        ctx,
        @src(),
        &kit.data_palette_open,
        &kit.data_palette_state,
        commands,
        .{ .tag = "data_palette", .groups = &.{ "File", "Settings" }, .open_on_shortcut = true },
    );
    if (result.picked) |index| kit.data_command = index;
}

const ShellNav = enum(u8) {
    workspace,
    tasks,
    settings,

    fn label(nav: ShellNav) []const u8 {
        return switch (nav) {
            .workspace => "Workspace",
            .tasks => "Tasks",
            .settings => "Settings",
        };
    }
};

fn shell_page(kit: *GalleryKit, ctx: *Context) Error!void {
    try kit.shell_title(ctx);
    {
        _ = try component.row_begin(ctx, @src(), .{ .width = .grow, .height = .grow });
        defer component.row_end(ctx);
        // The sidebar can switch sides during input. Draw it once in this frame.
        const side = kit.shell_side;
        if (side == .left) try kit.shell_sidebar(ctx);
        try kit.shell_body(ctx);
        if (side == .right) try kit.shell_sidebar(ctx);
    }
    try kit.shell_status(ctx);
}

fn shell_title(kit: *GalleryKit, ctx: *Context) Error!void {
    const title = @import("title_bar.zig");
    const frame = try title.title_bar_begin(ctx, @src(), .{
        .tag = "shell_title",
        .controls = if (kit.shell_maximized) .maximized else .normal,
    });
    {
        try title.title_slot_begin(ctx, @src(), .content, .{});
        defer title.title_slot_end(ctx);
        _ = try element.label(ctx, @src(), "Studio", .{ .role = .bold, .wrap = .none });
        if (try title.breadcrumbs(ctx, @src(), frame, &.{
            .{ .label = "Home", .tag = "shell_home" },
            .{ .label = kit.shell_nav.label(), .current = true },
        }, .{})) |_| {
            kit.shell_nav = .workspace;
            ctx.refresh(@src());
        }
    }
    {
        try title.title_slot_begin(ctx, @src(), .status, .{});
        defer title.title_slot_end(ctx);
        try Badge.draw(ctx, @src(), "Online", .{ .tone = .success });
    }
    const action = try title.title_bar_end(ctx, @src(), frame);
    if (action != .none) {
        kit.shell_action = action;
        if (action == .maximize) kit.shell_maximized = !kit.shell_maximized;
        ctx.refresh(@src());
    }
}

fn shell_sidebar(kit: *GalleryKit, ctx: *Context) Error!void {
    const side = @import("sidebar.zig");
    const menu = @import("menu.zig");
    const frame = try side.sidebar_begin(ctx, @src(), .{
        .tag = "shell_sidebar",
        .side = kit.shell_side,
        .collapsed = kit.shell_collapsed,
    });
    defer side.sidebar_end(ctx);
    {
        try side.sidebar_group_begin(ctx, @src(), "Project", .{});
        defer side.sidebar_group_end(ctx);
        {
            try side.sidebar_header_begin(ctx, @src(), frame, "Project", .{});
            defer side.sidebar_header_end(ctx);
            if (try IconButton.button(ctx, @src(), .plus, .{ .tooltip_text = "Open tasks" })) {
                kit.shell_nav = .tasks;
                ctx.refresh(@src());
            }
        }
        const workspace = try side.sidebar_item(ctx, @src(), frame, "Workspace", .{
            .tag = "shell_workspace",
            .icon = .folder,
            .active = kit.shell_nav == .workspace,
        });
        const tasks = try side.sidebar_item(ctx, @src(), frame, "Tasks", .{
            .tag = "shell_tasks",
            .icon = .file,
            .depth = 1,
            .badge = "3",
            .active = kit.shell_nav == .tasks,
        });
        const menu_result = try menu.context_menu(ctx, @src(), tasks.id, &kit.shell_menu, &.{
            .{ .label = "Show task details" },
        }, .{});
        if (workspace.fired or tasks.fired or menu_result.picked != null) {
            kit.shell_nav = if (workspace.fired) .workspace else .tasks;
            if (menu_result.picked != null) kit.shell_details = true;
            ctx.refresh(@src());
        }
    }
    try side.sidebar_footer_begin(ctx, @src(), frame, .{ .tag = "shell_footer" });
    defer side.sidebar_footer_end(ctx);
    if (try IconButton.button(ctx, @src(), .settings, .{ .tooltip_text = "Settings" })) {
        kit.shell_nav = .settings;
        ctx.refresh(@src());
    }
}

fn shell_body(kit: *GalleryKit, ctx: *Context) Error!void {
    const toolbar = @import("toolbar.zig");
    _ = try component.column_begin(ctx, @src(), .{
        .width = .grow,
        .height = .grow,
        .padding = .sm,
        .gap = .sm,
    });
    defer component.column_end(ctx);
    const picked = try toolbar.toolbar_begin(ctx, @src(), .{
        .tag = "shell_toolbar",
        .size = .medium,
        .commands = &.{
            .{
                .icon = if (kit.shell_side == .left) .panel_left else .panel_right,
                .label = "Sidebar",
                .tag = "shell_collapse",
                .on = !kit.shell_collapsed,
            },
            .{ .icon = .split, .tag = "shell_move", .tooltip_text = "Move sidebar" },
            .{ .icon = .copy, .disabled = true, .separator_before = true },
        },
    });
    toolbar.toolbar_end(ctx);
    if (picked) |index| {
        switch (index) {
            0 => kit.shell_collapsed = !kit.shell_collapsed,
            1 => kit.shell_side = if (kit.shell_side == .left) .right else .left,
            else => unreachable,
        }
        ctx.refresh(@src());
    }
    _ = try element.label(ctx, @src(), kit.shell_nav.label(), .{ .role = .h3 });
    if (kit.shell_details) _ = try element.label(ctx, @src(), "3 tasks in this workspace", .{});
}

fn shell_status(kit: *GalleryKit, ctx: *Context) Error!void {
    const status = @import("status_bar.zig");
    const frame = try status.status_bar_begin(ctx, @src(), .{ .tag = "shell_status" });
    defer status.status_bar_end(ctx);
    {
        try status.status_region_begin(ctx, @src(), .left, .{});
        defer status.status_region_end(ctx);
        try status.status_label(ctx, @src(), "Synced", .{ .color = .success });
        try status.status_separator(ctx, @src(), .none);
        try status.status_label(ctx, @src(), "Local", .{});
    }
    {
        try status.status_region_begin(ctx, @src(), .center, .{});
        defer status.status_region_end(ctx);
        const message = switch (kit.shell_action) {
            .none => "Ready",
            .minimize => "Minimize requested",
            .maximize => if (kit.shell_maximized) "Maximize requested" else "Restore requested",
            .close => "Close requested",
        };
        try status.status_label(ctx, @src(), message, .{});
    }
    {
        try status.status_region_begin(ctx, @src(), .right, .{});
        defer status.status_region_end(ctx);
        if (try status.status_button(ctx, @src(), frame, "Details", .{ .tag = "shell_info" })) {
            kit.shell_details = !kit.shell_details;
            ctx.refresh(@src());
        }
    }
}

test "ymui gallery: shell composes four kit components and keeps its state" {
    const gpa = std.testing.allocator;
    for ([_]metrics.Metrics{ .cells(76, 24), .pixels(.{ .width = 720, .height = 420 }, 1) }) |m| {
        const ctx = try Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var t: @import("testing.zig").Testing = .init(gpa, m);
        defer t.deinit();
        var kit: GalleryKit = .{ .page = .shell };
        _ = try t.settle(ctx, &kit);
        const tags = [_][]const u8{ "shell_title", "shell_sidebar", "shell_toolbar", "shell_status" };
        for (tags) |tag| {
            try std.testing.expect(ctx.find_tag(tag) != null);
        }
        try t.click_tag(ctx, "shell_tasks");
        _ = try t.settle(ctx, &kit);
        try std.testing.expectEqual(.tasks, kit.shell_nav);
        try t.click_tag(ctx, "shell_collapse");
        _ = try t.settle(ctx, &kit);
        try std.testing.expect(kit.shell_collapsed);
        try t.click_tag(ctx, "shell_move");
        _ = try t.settle(ctx, &kit);
        try std.testing.expectEqual(.right, kit.shell_side);
        try t.click_tag(ctx, "shell_info");
        _ = try t.settle(ctx, &kit);
        try std.testing.expect(kit.shell_details);
    }
}

const PanelDiff = @import("diff.zig");
const PanelDock = @import("dock.zig");
const PanelSettings = @import("kit/settings_page.zig");
const PANEL_PATCH = "--- a/welcome.txt\n+++ b/welcome.txt\n@@ -1,5 +1,6 @@\n" ++
    " Getting started\n Create a project\n Open a workspace\n-Use the old command\n" ++
    "+Run the new command\n+Check the result\n Enjoy your work\n";

fn panels_page(kit: *GalleryKit, ctx: *Context) Error!void {
    try kit.panels_actions(ctx);
    var lines: [7]PanelDiff.Line = undefined;
    var hunks: [1]PanelDiff.Hunk = undefined;
    const patch = PanelDiff.parse(PANEL_PATCH, &lines, &hunks) catch unreachable;
    var rows: [lines.len]PanelDiff.DisplayRow = undefined;
    var indices: [lines.len]u32 = undefined;
    const view = PanelDiff.prepare(&patch, &rows, &indices, .{
        .mode = kit.panels_mode,
        .fold_context = 2,
    }) catch unreachable;
    _ = try PanelDiff.diff(ctx, @src(), &patch, &kit.panels_diff_selection, .{
        .tag = "panels.diff",
        .key = .{ .number = @backingInt(kit.panels_mode) },
        .visible_rows = 4,
        .presentation = view,
    });
    var dock_content: PanelDock.Content = .{ .draw = panels_dock_content };
    _ = try PanelDock.dock(ctx, @src(), &kit.panels_layout, .{
        .left = &.{"Files"},
        .center = &.{ "Editor", "Preview" },
        .right = &.{"Outline"},
        .bottom = &.{"Log"},
    }, &dock_content, .{
        .tag = "panels.dock",
        .height = .{ .fixed = 6 * ctx.metrics.control_height(.compact) },
    });
    try kit.panels_settings(ctx);
}

fn panels_actions(kit: *GalleryKit, ctx: *Context) Error!void {
    _ = try element.box_begin(ctx, @src(), .{ .gap = .sm, .width = .grow, .clip_x = true });
    defer ctx.close();
    if (try Button.draw(ctx, @src(), "Split diff", .{
        .tag = "panels.split",
        .size = .compact,
        .on = kit.panels_mode == .split,
    })) {
        kit.panels_mode = if (kit.panels_mode == .split) .unified else .split;
    }
    for (std.enums.values(PanelDock.Edge)) |edge| {
        const text, const tag, const dock = switch (edge) {
            .left => .{ "Files", "panels.files", &kit.panels_layout.left },
            .right => .{ "Outline", "panels.outline", &kit.panels_layout.right },
            .bottom => .{ "Log", "panels.log", &kit.panels_layout.bottom },
        };
        if (try Button.draw(ctx, @src(), text, .{
            .key = .{ .number = @backingInt(edge) },
            .tag = tag,
            .size = .compact,
            .on = dock.visible,
        })) kit.panels_layout.set_visible(edge, !dock.visible);
    }
}

fn panels_dock_content(
    _: *PanelDock.Content,
    ctx: *Context,
    region: PanelDock.Region,
    index: u32,
    _: bool,
) Error!void {
    const text = switch (region) {
        .center => if (index == 0) "Edit welcome.txt" else "Preview welcome.txt",
        .left => "welcome.txt",
        .right => "Getting started",
        .bottom => "Project loaded",
    };
    _ = try element.label(ctx, @src(), text, .{ .color = .muted, .wrap = .none });
}

fn panels_settings(kit: *GalleryKit, ctx: *Context) Error!void {
    var query: text_input.TextBuffer = .{
        .bytes = &kit.panels_query_bytes,
        .len = kit.panels_query_len,
    };
    const result = try PanelSettings.new(&.{
        .pages = &.{
            .{ .title = "Editor", .icon = .settings, .groups = .{ .end = 1 } },
            .{ .title = "Startup", .icon = .folders, .groups = .{ .first = 1, .end = 2 } },
        },
        .groups = &.{
            .{
                .title = "Display",
                .description = "These settings apply to text files.",
                .footer = "Changes take effect immediately.",
                .items = .{ .end = 2 },
            },
            .{
                .title = "Workspace",
                .variant = .surface,
                .items = .{ .first = 2, .end = 3 },
            },
        },
        .items = &.{
            .{ .title = "Wrap text", .dirty = !kit.panels_wrap },
            .{ .title = "Line numbers", .dirty = !kit.panels_numbers },
            .{ .title = "Restore last project", .dirty = kit.panels_restore },
        },
    }, &kit.panels_settings_selection, &query, &kit.panels_settings_content)
        .tag("panels.settings")
        .show(ctx, @src());
    kit.panels_query_len = query.len;
    for (result.slice()) |event| {
        switch (event) {
            .page, .select_item => {},
            .reset => |index| {
                panels_setting_value(kit, index).* = index != 2;
                ctx.refresh(@src());
            },
        }
    }
}

fn panels_setting_value(kit: *GalleryKit, index: u32) *bool {
    return switch (index) {
        0 => &kit.panels_wrap,
        1 => &kit.panels_numbers,
        2 => &kit.panels_restore,
        else => unreachable,
    };
}

fn panels_setting_control(
    content: *PanelSettings.Content,
    ctx: *Context,
    index: u32,
    disabled: bool,
) Error!void {
    const kit: *GalleryKit = @fieldParentPtr("panels_settings_content", content);
    _ = try Checkbox.new(.none).label("Enabled").checked(panels_setting_value(kit, index))
        .disabled(disabled).show(ctx, @src());
}

test "ymui gallery: panels shows the diff, dock and settings at both densities" {
    const gpa = std.testing.allocator;
    for ([_]metrics.Metrics{ .cells(90, 30), .pixels(.{ .width = 900, .height = 620 }, 1) }) |m| {
        const ctx = try Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var t: @import("testing.zig").Testing = .init(gpa, m);
        defer t.deinit();
        var kit: GalleryKit = .{ .page = .panels };
        _ = try t.settle(ctx, &kit);
        const tags = [_][]const u8{
            "panels.diff.fold.0", "panels.dock.center", "panels.settings.item.0",
        };
        for (tags) |tag| {
            try std.testing.expect(ctx.find_tag(tag) != null);
        }
        try t.click_tag(ctx, "panels.split");
        _ = try t.settle(ctx, &kit);
        try std.testing.expectEqual(.split, kit.panels_mode);
        try t.click_tag(ctx, "panels.files");
        _ = try t.settle(ctx, &kit);
        try std.testing.expectEqual(null, ctx.find_tag("panels.dock.left"));
        try t.click_tag(ctx, "panels.settings.search");
        try t.paste("project");
        _ = try t.settle(ctx, &kit);
        try std.testing.expect(ctx.find_tag("panels.settings.match.2") != null);
    }
}
