//! The components on top of the elements: flex rows and columns, a spacer, an icon button, a
//! list item, a toggle, a divider and a segmented control. Each takes `@src()` first, tokens and
//! a style; it reads its events before it draws (`element.interact`), and a tab stop shows the
//! focus ring after Tab only.

const std = @import("std");
const metrics = @import("metrics.zig");
const command = @import("command.zig");
const id_file = @import("id.zig");
const context = @import("context.zig");
const element = @import("element.zig");

const Context = context.Context;
const Error = context.Error;
const Id = id_file.Id;
const Key = id_file.Key;
const BoxOptions = element.BoxOptions;
const SourceLocation = std.lang.SourceLocation;

/// Opens a row: its children go from left to right.
pub fn row_begin(ctx: *Context, src: SourceLocation, options: BoxOptions) Error!Id {
    var row = options;
    row.direction = .row;
    return element.box_begin(ctx, src, row);
}

/// Opens a column: its children go from top to bottom.
pub fn column_begin(ctx: *Context, src: SourceLocation, options: BoxOptions) Error!Id {
    var column = options;
    column.direction = .column;
    return element.box_begin(ctx, src, column);
}

pub const row_end = element.box_end;
pub const column_end = element.box_end;

/// Takes the space that is left in its row or column.
pub fn spacer(ctx: *Context, src: SourceLocation, key: Key) Error!void {
    _ = try element.box_begin(ctx, src, .{ .key = key, .width = .grow, .height = .grow });
    element.box_end(ctx);
}

pub const Orientation = enum(u8) { horizontal, vertical };

pub const DividerOptions = struct {
    key: Key = .none,
    orientation: Orientation = .horizontal,
};

/// A line across its row (vertical) or column (horizontal): a box as thick as a thin border,
/// with its border on one side.
pub fn divider(ctx: *Context, src: SourceLocation, options: DividerOptions) Error!void {
    const thickness: f32 = @floatFromInt(ctx.metrics.border(.thin));
    _ = try element.box_begin(ctx, src, switch (options.orientation) {
        .horizontal => .{
            .key = options.key,
            .width = .grow,
            .height = .{ .fixed = thickness },
            .border = .thin,
            .border_sides = .{ .left = false, .right = false, .bottom = false },
        },
        .vertical => .{
            .key = options.key,
            .width = .{ .fixed = thickness },
            .height = .grow,
            .border = .thin,
            .border_sides = .{ .right = false, .top = false, .bottom = false },
        },
    });
    element.box_end(ctx);
}

pub const IconButtonOptions = struct {
    tip: []const u8 = "",
    accessible_label: ?[]const u8 = null,
    key: Key = .none,
    tag: []const u8 = "",
    on: bool = false,
    disabled: bool = false,
    tab_index: u16 = 0,
};

/// A button with an icon and no frame. True on a click or on Enter or Space.
pub fn icon_button(ctx: *Context, src: SourceLocation, icon: command.Icon, options: IconButtonOptions) Error!bool {
    std.debug.assert(icon != .none);
    const id = try ctx.make_id(src, options.key);
    const hit = try element.interact(ctx, src, id, .{ .disabled = options.disabled, .tab_index = options.tab_index });
    const states = hit.states(options.on, options.disabled);
    const resolved = try element.resolve_hover(ctx, src, id, .icon, states);
    const side = element.ButtonSize.medium.height(&ctx.metrics);
    try element.styled_open(ctx, id, resolved, .{
        .padding = if (ctx.metrics.unit == .pixel) .none else .xs,
        .width = side,
        .height = side,
        .align_x = .center,
        .align_y = .center,
        .overlay_border = true,
        .tag = options.tag,
        .semantic = .button,
        .accessible_label = options.accessible_label orelse @tagName(icon),
    });
    try @import("tooltip.zig").request(ctx, id, options.tip, .below);
    _ = try element.label(ctx, src, icon.glyph(), .{
        .color = resolved.text(),
        .icon = icon,
        .icon_size = .medium,
        .wrap = .none,
    });
    ctx.close();
    return hit.fired();
}

pub const ListItemOptions = struct {
    /// When supplied, use the full list row, with its label inset.
    row_height: ?f32 = null,
    key: Key = .none,
    tag: []const u8 = "",
    selected: bool = false,
    disabled: bool = false,
    icon: command.Icon = .none,
    tab_index: u16 = 0,
};

/// A row of a list as wide as the list: the selected row is filled. True on a click or on
/// Enter or Space.
pub fn list_item(ctx: *Context, src: SourceLocation, text: []const u8, options: ListItemOptions) Error!bool {
    const id = try ctx.make_id(src, options.key);
    const hit = try element.interact(ctx, src, id, .{ .disabled = options.disabled, .tab_index = options.tab_index });
    const states = hit.states(options.selected, options.disabled);
    const resolved = try element.resolve_hover(ctx, src, id, .list, states);
    try element.styled_open(ctx, id, resolved, .{
        .padding = if (options.row_height != null) .none else .xs,
        .padding_x = if (options.row_height != null) .md else null,
        .height = if (options.row_height) |h| .{ .fixed = h } else .fit,
        .align_y = .center,
        .gap = if (options.row_height != null) .md else .sm,
        .width = .grow,
        .tag = options.tag,
        .semantic = .list_item,
        .accessible_label = text,
    });
    if (options.icon != .none) {
        _ = try element.label(ctx, src, options.icon.glyph(), .{
            .key = .{ .text = "icon" },
            .color = resolved.text(),
            .icon = options.icon,
            .wrap = .none,
        });
    }
    _ = try element.label(ctx, src, text, .{ .color = resolved.text(), .wrap = .none });
    ctx.close();
    return hit.fired();
}

pub const ToggleOptions = struct {
    key: Key = .none,
    tag: []const u8 = "",
    disabled: bool = false,
    tab_index: u16 = 0,
};

/// A switch with a label. A click, Enter or Space flips `on`; true when it flipped.
pub fn toggle(ctx: *Context, src: SourceLocation, text: []const u8, on: *bool, options: ToggleOptions) Error!bool {
    const id = try ctx.make_id(src, options.key);
    const hit = try element.interact(ctx, src, id, .{ .disabled = options.disabled, .tab_index = options.tab_index });
    const flipped = hit.fired();
    if (flipped) on.* = !on.*;
    const states = hit.states(on.*, options.disabled);
    // Both the track and the label are clickable. Only the track changes its surface.
    try element.box_open(ctx, id, .{
        .states = states,
        .overlay_border = true,
        .align_y = .center,
        .gap = .md,
        .tag = options.tag,
        .semantic = .toggle,
        .accessible_label = text,
    });
    var track = element.resolve(ctx, .toggle, .xs, states);
    const track_id = try ctx.make_id(src, .{ .text = "track" });
    const pixel = ctx.metrics.unit == .pixel;
    const scale = ctx.metrics.line / 20;
    track.radius = .bubble;
    try element.styled_open(ctx, track_id, track, .{
        .width = .{ .fixed = if (pixel) 36 * scale else 2 },
        .height = .{ .fixed = if (pixel) 20 * scale else 1 },
        .padding = .xs,
        .align_x = if (on.*) .end else .start,
        .align_y = .center,
    });
    const knob: element.Sizing = .{ .fixed = if (pixel) 16 * scale else 1 };
    _ = try element.box_begin(ctx, @src(), .{
        .width = knob,
        .height = knob,
        .radius = .card,
        .fill = if (options.disabled) .faint else .strong,
    });
    ctx.close();
    ctx.close();
    const color: command.ColorToken = if (options.disabled)
        .faint
    else if (hit.ring) .strong else .text;
    _ = try element.label(ctx, src, text, .{ .color = color, .wrap = .none });
    ctx.close();
    return flipped;
}

pub const SegmentedOptions = struct {
    accessible_label: []const u8 = "",
    key: Key = .none,
    tag: []const u8 = "",
    disabled: bool = false,
    tab_index: u16 = 0,
};

/// One choice of a few options in a frame: one tab stop; Left and Right move the choice while
/// it holds the focus, and a click on an option chooses it. True when `selected` changed.
pub fn segmented(
    ctx: *Context,
    src: SourceLocation,
    options_text: []const []const u8,
    selected: *u32,
    options: SegmentedOptions,
) Error!bool {
    std.debug.assert(options_text.len > 0);
    std.debug.assert(selected.* < options_text.len);
    const count: u32 = @intCast(options_text.len);
    const id = try ctx.make_id(src, options.key);
    const hit = try element.interact(ctx, src, id, .{ .disabled = options.disabled, .tab_index = options.tab_index });
    const before = selected.*;
    if (hit.focused) {
        for (ctx.frame_events()) |*event| {
            if (event.handled) continue;
            const key = switch (event.data) {
                .key => |key| key,
                else => continue,
            };
            if (!key.mods.is_none()) continue;
            switch (key.code) {
                .left => selected.* = if (selected.* == 0) 0 else selected.* - 1,
                .right => selected.* = @min(selected.* + 1, count - 1),
                else => continue,
            }
            ctx.handle(event, src);
        }
    }
    const pixel = ctx.metrics.unit == .pixel;
    var group_states = hit.states(false, options.disabled);
    if (pixel) group_states.focus = false;
    var frame = element.resolve(ctx, .segmented, .none, group_states);
    if (pixel) frame.radius = .group;
    try element.styled_open(ctx, id, frame, .{
        .height = if (pixel) .{ .fixed = 28 * ctx.metrics.line / 20 } else .fit,
        .padding = if (pixel) .xs else .none,
        .overlay_border = pixel,
        .tag = options.tag,
        .semantic = .segmented,
        .accessible_label = options.accessible_label,
    });
    for (options_text, 0..) |text, index| {
        const option_id = try ctx.make_id(src, .{ .number = index });
        const option_hit = try element.interact(ctx, src, option_id, .{ .tab = null, .disabled = options.disabled });
        if (option_hit.clicked) selected.* = @intCast(index);
        const chosen = selected.* == index;
        var states = option_hit.states(chosen, options.disabled);
        states.focus = pixel and chosen and hit.ring;
        var look = element.resolve(ctx, .segment, .xs, states);
        if (pixel) look.radius = .inner;
        try element.styled_open(ctx, option_id, look, .{
            .padding = if (pixel) .none else .xs,
            .padding_x = if (pixel) .row_gap else null,
            .overlay_border = pixel,
            .height = if (pixel) .grow else .fit,
            .align_y = .center,
            .semantic = .choice,
            .accessible_label = text,
        });
        _ = try element.label(ctx, src, text, .{ .color = look.text(), .wrap = .none });
        ctx.close();
    }
    ctx.close();
    return selected.* != before;
}
