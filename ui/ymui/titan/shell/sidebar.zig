//! A navigation column with groups, a compact icon rail, and a footer slot.
//! The caller owns the active item, group visibility, and collapsed state.

const std = @import("std");
const badges = @import("../content/badges.zig");
const Badge = @import("../content/kit_badge.zig");
const command = @import("ymui").command;
const component = @import("ymui").component;
const context = @import("ymui").context;
const element = @import("ymui").element;
const id_file = @import("ymui").id;
const tooltip = @import("../overlays/tooltip.zig");

const Context = context.Context;
const Error = context.Error;
const Id = id_file.Id;
const Key = id_file.Key;
const SourceLocation = std.lang.SourceLocation;

pub const DEPTH_MAX = 4;
pub const Side = enum(u8) { left, right };

pub const SidebarOptions = struct {
    key: Key = .none,
    tag: []const u8 = "",
    disabled: bool = false,
    tab_index: u16 = 0,
    side: Side = .left,
    collapsed: bool = false,
    /// Expanded width in frame units. Null uses the default for cells or pixels.
    width: ?f32 = null,
    height: element.Sizing = .grow,
};

pub const Frame = struct {
    collapsed: bool,
    disabled: bool,
    tab_index: u16,
};

/// Put the panel on the desired side in the parent layout. `side` puts the border on the
/// edge facing the content. End the column with `sidebar_end`.
pub fn sidebar_begin(ctx: *Context, src: SourceLocation, options: SidebarOptions) Error!Frame {
    const pixels = ctx.metrics.unit == .pixel;
    const expanded = options.width orelse (ctx.metrics.line * (if (pixels) @as(f32, 10) else 20));
    const inset: f32 = @floatFromInt(ctx.metrics.space(.sm));
    const border: f32 = @floatFromInt(ctx.metrics.border(.thin));
    const rail = if (pixels) ctx.metrics.control_height(.medium) else 2;
    std.debug.assert(expanded > 0);
    _ = try element.box_begin(ctx, src, .{
        .key = options.key,
        .tag = options.tag,
        .semantic = .group,
        .direction = .column,
        .width = .{ .fixed = if (options.collapsed) rail + 2 * inset + border else expanded },
        .height = options.height,
        .fill = .surface,
        .border = .thin,
        .border_sides = .{
            .left = options.side == .right,
            .right = options.side == .left,
            .top = false,
            .bottom = false,
        },
        .padding = .sm,
        .gap = .sm,
        .clip_x = true,
    });
    return .{
        .collapsed = options.collapsed,
        .disabled = options.disabled,
        .tab_index = options.tab_index,
    };
}

pub const sidebar_end = element.box_end;

pub const SlotOptions = struct {
    key: Key = .none,
    tag: []const u8 = "",
};

/// Opens a named column for a group of navigation items.
pub fn sidebar_group_begin(
    ctx: *Context,
    src: SourceLocation,
    label: []const u8,
    options: SlotOptions,
) Error!void {
    _ = try element.box_begin(ctx, src, .{
        .key = options.key,
        .tag = options.tag,
        .semantic = .group,
        .accessible_label = label,
        .direction = .column,
        .width = .grow,
        .gap = .xs,
    });
}

pub const sidebar_group_end = element.box_end;

/// Opens a group header row. Add actions in this row, and inherit `frame.disabled` and
/// `frame.tab_index` when drawing them. Omit the header if it has no actions in icon mode.
pub fn sidebar_header_begin(
    ctx: *Context,
    src: SourceLocation,
    frame: Frame,
    title: []const u8,
    options: SlotOptions,
) Error!void {
    _ = try element.box_begin(ctx, src, .{
        .key = options.key,
        .tag = options.tag,
        .width = .grow,
        .align_x = if (frame.collapsed) .center else .start,
        .align_y = .center,
        .gap = .xs,
    });
    errdefer ctx.close();
    if (frame.collapsed) return;
    _ = try element.label(ctx, @src(), title, .{
        .color = .muted,
        .role = .small,
        .wrap = .none,
    });
    _ = try element.box_begin(ctx, @src(), .{ .width = .grow });
    ctx.close();
}

pub const sidebar_header_end = element.box_end;

pub const ItemOptions = struct {
    key: Key = .none,
    tag: []const u8 = "",
    disabled: bool = false,
    tab_index: ?u16 = null,
    icon: command.Icon,
    depth: u8 = 0,
    active: bool = false,
    badge: []const u8 = "",
    badge_tone: badges.Tone = .accent,
};

pub const ItemResult = struct {
    /// Can anchor a menu via `ContextMenu`.
    id: Id,
    fired: bool,
};

/// Draws one visible row. Use stable keys for rows in a loop. Change the active item in the
/// caller on `fired`. In icon mode the label is a tooltip and a badge becomes a small dot.
pub fn sidebar_item(
    ctx: *Context,
    src: SourceLocation,
    frame: Frame,
    label: []const u8,
    options: ItemOptions,
) Error!ItemResult {
    if (options.depth > DEPTH_MAX) return error.TooDeep;
    std.debug.assert(options.icon != .none);
    std.debug.assert(label.len > 0);
    const id = try ctx.make_id(src, options.key);
    const disabled = frame.disabled or options.disabled;
    const hit = try element.interact(ctx, src, id, .{
        .disabled = disabled,
        .tab_index = options.tab_index orelse frame.tab_index,
    });
    const states = hit.states(options.active, disabled);
    const look = try element.resolve_hover(ctx, src, id, .list, states);
    const pixels = ctx.metrics.unit == .pixel;
    try element.styled_open(ctx, id, look, .{
        .tag = options.tag,
        .semantic = .list_item,
        .accessible_label = label,
        .width = .grow,
        .height = .{ .fixed = ctx.metrics.control_height(.medium) },
        .padding_x = if (frame.collapsed) .none else .sm,
        .align_x = if (frame.collapsed) .center else .start,
        .align_y = .center,
        .gap = if (frame.collapsed) .xs else .sm,
        .overlay_border = pixels,
    });
    defer ctx.close();
    if (!frame.collapsed and options.depth > 0) {
        const depth: f32 = @floatFromInt(options.depth);
        const step: f32 = @floatFromInt(ctx.metrics.space(.xl));
        _ = try element.box_begin(ctx, @src(), .{ .width = .{ .fixed = depth * step } });
        ctx.close();
    }
    const icon = try element.label(ctx, @src(), options.icon.glyph(), .{
        .icon = options.icon,
        .color = look.text(),
        .mods = if (frame.collapsed) look.focus_mark(&ctx.metrics) else .{},
        .wrap = .none,
    });
    if (frame.collapsed) {
        try tooltip.Tooltip.new(id).text(label).side(if (pixels) .below else .beside).show(ctx);
        if (options.badge.len > 0) _ = try element.label(ctx, @src(), "•", .{
            .role = .small,
            .color = if (disabled) look.text() else badges.tone_color(options.badge_tone),
            .accessible_label = options.badge,
            .wrap = .none,
        });
    } else {
        _ = try element.box_begin(ctx, @src(), .{ .width = .grow, .clip_x = true });
        {
            defer ctx.close();
            const title = try element.label(ctx, @src(), label, .{
                .color = look.text(),
                .mods = look.focus_mark(&ctx.metrics),
                .wrap = .none,
            });
            ctx.align_icon_to_label(icon, title);
        }
        if (options.badge.len > 0) try Badge.draw(ctx, @src(), options.badge, .{
            .tone = options.badge_tone,
            .disabled = disabled,
        });
    }
    return .{ .id = id, .fired = hit.fired() };
}

/// Pushes the footer to the bottom when the sidebar has extra height. Call once, after groups.
pub fn sidebar_footer_begin(
    ctx: *Context,
    src: SourceLocation,
    frame: Frame,
    options: SlotOptions,
) Error!void {
    try component.spacer(ctx, @src(), options.key);
    _ = try element.box_begin(ctx, src, .{
        .key = options.key,
        .tag = options.tag,
        .width = .grow,
        .align_x = if (frame.collapsed) .center else .start,
        .align_y = .center,
        .gap = .sm,
    });
}

pub const sidebar_footer_end = element.box_end;
