//! A path with navigable ancestors and a static current location.

const std = @import("std");
const context = @import("ymui").context;
const element = @import("ymui").element;
const Icon = @import("ymui").command.Icon;
const Key = @import("ymui").id.Key;
const Context = context.Context;
const Error = context.Error;
const SourceLocation = std.lang.SourceLocation;

pub const PARTS_MAX = 16;

pub const Part = struct {
    label: []const u8,
    tag: []const u8 = "",
    disabled: bool = false,
};

pub const BreadcrumbsOptions = struct {
    key: Key = .none,
    tag: []const u8 = "",
    disabled: bool = false,
    tab_index: u16 = 0,
    accessible_label: []const u8 = "Path",
};

/// Return the zero-based index of the activated ancestor. The last part is not a link.
pub fn breadcrumbs(
    ctx: *Context,
    src: SourceLocation,
    parts: []const Part,
    options: BreadcrumbsOptions,
) Error!?u32 {
    std.debug.assert(parts.len <= PARTS_MAX);
    _ = try element.box_begin(ctx, src, .{
        .key = options.key,
        .tag = options.tag,
        .semantic = .group,
        .accessible_label = options.accessible_label,
        .align_y = .center,
        .gap = .sm,
    });
    defer ctx.close();
    var picked: ?u32 = null;
    for (parts, 0..) |part, index| {
        if (index > 0) _ = try element.label(ctx, @src(), Icon.chevron_right.glyph(), .{
            .key = .{ .number = index },
            .icon = .chevron_right,
            .color = .muted,
            .wrap = .none,
        });
        const id = try ctx.make_id(@src(), .{ .number = index });
        const current = index + 1 == parts.len;
        const disabled = options.disabled or part.disabled;
        const hit = try element.interact(ctx, src, id, .{
            .disabled = disabled or current,
            .tab_index = options.tab_index,
        });
        if (hit.fired()) picked = @intCast(index);
        const states = hit.states(current, disabled);
        var look = element.resolve(ctx, .link, .none, states);
        if (hit.ring and ctx.metrics.unit == .pixel) look.border = .focus;
        const color = if (current and !disabled) .strong else look.text();
        try element.styled_open(ctx, id, look, .{
            .tag = part.tag,
            .semantic = if (current) .text else .link,
            .accessible_label = part.label,
            .height = .{ .fixed = ctx.metrics.control_height(.default) },
            .align_y = .center,
            .overlay_border = true,
        });
        defer ctx.close();
        _ = try element.label(ctx, @src(), part.label, .{
            .color = color,
            .mods = .{ .underline = hit.hovered or look.focus_mark(&ctx.metrics).underline },
            .wrap = .none,
        });
    }
    return picked;
}
