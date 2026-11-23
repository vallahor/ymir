//! The title strip over the cards: the breadcrumb in its middle (`project › session`, and the
//! session's menu button `⋯` while a session is open) and, at its right edge, the pill of the
//! two side toggles. The growing places on the two sides of the breadcrumb take the same
//! width, so the breadcrumb stays in the middle of the strip.

const std = @import("std");
const ymui = @import("ymui");
const view_key = @import("view_key.zig");
const frame_layout = @import("frame_layout.zig");

const Context = ymui.Context;
const Sizes = frame_layout.Sizes;
const Panels = frame_layout.Panels;
const Side = frame_layout.Side;
const ColorToken = ymui.command.ColorToken;
const Icon = ymui.command.Icon;
const SourceLocation = std.lang.SourceLocation;
const assert = std.debug.assert;

pub const Error = frame_layout.Error;

/// The texts of the breadcrumb.
pub const Crumbs = struct {
    /// The project folder's name; empty: no project part.
    project: []const u8,
    /// The open session's title, else "New session".
    session: []const u8,
    /// A session is open: its menu button shows.
    session_open: bool,
};

/// Draws the strip; the side whose toggle was clicked, else null. The toggle shows from the
/// next frame on: the cards of this frame are already sized.
pub fn draw(ctx: *Context, sizes: Sizes, crumbs: Crumbs, panels: *const Panels) Error!?Side {
    assert(sizes.title > 0);
    var toggled: ?Side = null;
    _ = try ymui.row_begin(ctx, @src(), .{
        .tag = "title",
        .width = .grow,
        .height = .{ .fixed = sizes.title },
        .align_y = .center,
    });
    const key = view_key.hash(.{ .title = .{
        .project = crumbs.project,
        .session = crumbs.session,
        .open = crumbs.session_open,
        .left = panels.shown(.left),
        .right = panels.shown(.right),
    } });
    if (try ymui.view.begin(ctx, @src(), key)) {
        defer ymui.view.end(ctx);
        try space(ctx, @src(), sizes.title_pad_left);
        try ymui.spacer(ctx, @src(), .none);
        if (crumbs.project.len > 0) {
            try crumb_part(ctx, @src(), sizes, "crumb_project", crumbs.project, .muted);
            try separator(ctx, sizes);
        }
        try crumb_part(ctx, @src(), sizes, "crumb_session", crumbs.session, .strong);
        if (crumbs.session_open) {
            try space(ctx, @src(), sizes.gap);
            // The session's menu comes with the breadcrumb menus.
            _ = try icon_box(ctx, @src(), .more, sizes.chip, false, "session_menu");
        }
        _ = try ymui.row_begin(ctx, @src(), .{
            .width = .grow,
            .height = .grow,
            .align_y = .center,
        });
        try ymui.spacer(ctx, @src(), .none);
        _ = try ymui.row_begin(ctx, @src(), .{
            .tag = "panel_pair",
            .height = .{ .fixed = sizes.chip },
            .padding = .xs,
            .gap = .xs,
            .fill = .surface,
            .radius = if (ctx.metrics.unit == .pixel) .group else .round,
            .align_y = .center,
        });
        const left_shown = panels.shown(.left);
        if (try icon_box(ctx, @src(), .panel_left, sizes.toggle, left_shown, "toggle_side")) {
            toggled = .left;
        }
        const right_shown = panels.shown(.right);
        if (try icon_box(ctx, @src(), .panel_right, sizes.toggle, right_shown, "toggle_diff")) {
            toggled = .right;
        }
        ymui.row_end(ctx);
        ymui.row_end(ctx);
        try space(ctx, @src(), sizes.title_pad_right);
    }
    ymui.row_end(ctx);
    return toggled;
}

/// An empty place `width` wide; none for a width of 0.
fn space(ctx: *Context, src: SourceLocation, width: f32) Error!void {
    if (width <= 0) return;
    _ = try ymui.box_begin(ctx, src, .{ .width = .{ .fixed = width } });
    ymui.box_end(ctx);
}

/// A part of the breadcrumb: its text, cut at `crumb_max`; the hover fill says it is a button.
fn crumb_part(
    ctx: *Context,
    src: SourceLocation,
    sizes: Sizes,
    tag: []const u8,
    text: []const u8,
    color: ColorToken,
) Error!void {
    const id = try ctx.make_id(src, .none);
    const hit = try ymui.element.interact(ctx, src, id, .{ .tab = null });
    const width = @min(ctx.text_size(.ui, text).width + sizes.crumb_extra, sizes.crumb_max);
    try ymui.element.box_open(ctx, id, .{
        .tag = tag,
        .semantic = .button,
        .width = .{ .fixed = width },
        .height = .{ .fixed = sizes.chip },
        .padding_x = .sm,
        .fill = if (hit.hovered) .hover else .none,
        .radius = .round,
        .align_y = .center,
        .clip_x = true,
    });
    const text_color: ColorToken = if (hit.hovered) .strong else color;
    _ = try ymui.label(ctx, src, text, .{ .color = text_color, .wrap = .none });
    ymui.box_end(ctx);
}

/// The › between two parts, with clear space on its two sides.
fn separator(ctx: *Context, sizes: Sizes) Error!void {
    _ = try ymui.box_begin(ctx, @src(), .{
        .width = .{ .fixed = sizes.crumb_separator },
        .height = .{ .fixed = sizes.chip },
        .align_x = .center,
        .align_y = .center,
    });
    const icon: Icon = .chevron_right;
    _ = try ymui.label(ctx, @src(), icon.glyph(), .{
        .role = .small,
        .color = .faint,
        .icon = icon,
        .wrap = .none,
    });
    ymui.box_end(ctx);
}

/// A square button `size` wide with an icon in its middle, lit while `on`. True on a click.
fn icon_box(
    ctx: *Context,
    src: SourceLocation,
    icon: Icon,
    size: f32,
    on: bool,
    tag: []const u8,
) Error!bool {
    assert(icon != .none);
    const id = try ctx.make_id(src, .none);
    const hit = try ymui.element.interact(ctx, src, id, .{ .tab = null });
    var resolved = ymui.element.resolve(ctx, .icon, .none, hit.states(on, false));
    if (ctx.metrics.unit == .pixel and icon != .more) resolved.radius = .inner;
    try ymui.element.styled_open(ctx, id, resolved, .{
        .tag = tag,
        .semantic = .toggle,
        .width = .{ .fixed = size },
        .height = .{ .fixed = size },
        .align_x = .center,
        .align_y = .center,
    });
    _ = try ymui.label(ctx, src, icon.glyph(), .{
        .color = resolved.text(),
        .icon = icon,
        .wrap = .none,
    });
    ymui.box_end(ctx);
    return hit.fired();
}
