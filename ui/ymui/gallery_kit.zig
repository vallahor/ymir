//! The kit pages of the gallery: one page per group of components, so a capture shows one
//! group at a time (`ymir --gallery --page NAME`). Each page keeps the values of its controls
//! here; each component adds a section to its page with tags that tests reach.

const std = @import("std");
const context = @import("context.zig");
const element = @import("element.zig");
const component = @import("component.zig");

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
    _ = kit;
    _ = try element.label(ctx, @src(), "Checkboxes, radios and selects", .{ .color = .muted });
}

/// Button variants and sizes, badges, key caps, spinners and progress bars.
fn actions(kit: *GalleryKit, ctx: *Context) Error!void {
    _ = kit;
    _ = try element.label(ctx, @src(), "Buttons, badges and progress", .{ .color = .muted });
}
