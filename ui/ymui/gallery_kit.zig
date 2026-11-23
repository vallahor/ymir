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
pub const Page = enum(u8) { none, forms };

page: Page = .none,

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
    }
    component.column_end(ctx);
}

/// Form controls: fields, settings rows and the value controls.
fn forms(kit: *GalleryKit, ctx: *Context) Error!void {
    _ = kit;
    _ = try element.label(ctx, @src(), "Form controls", .{ .color = .muted });
}
