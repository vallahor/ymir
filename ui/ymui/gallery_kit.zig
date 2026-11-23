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

const GalleryKit = @This();
const Context = context.Context;
const Error = context.Error;

/// The pages; `none` shows the main gallery screen.
pub const Page = enum(u8) { none, forms, values, choices, actions };

page: Page = .none,

// Each page keeps its fields in its own block below, so the pages change apart.

// forms: fields, settings rows, sections.

// values: sliders and number inputs.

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
    }
    component.column_end(ctx);
}

/// Fields, settings rows and section headers.
fn forms(kit: *GalleryKit, ctx: *Context) Error!void {
    _ = kit;
    _ = try element.label(ctx, @src(), "Fields and settings rows", .{ .color = .muted });
}

/// Sliders, range sliders and number inputs.
fn values(kit: *GalleryKit, ctx: *Context) Error!void {
    _ = kit;
    _ = try element.label(ctx, @src(), "Sliders and number inputs", .{ .color = .muted });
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
    _ = kit;
    _ = try element.label(ctx, @src(), "Buttons, badges and progress", .{ .color = .muted });
}
