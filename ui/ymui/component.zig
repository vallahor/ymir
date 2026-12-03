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

/// A section starts with a title and a rule. Its tail includes the rule thickness.
pub fn section(ctx: *Context, src: SourceLocation, title: []const u8) Error!void {
    const pixel = ctx.metrics.unit == .pixel;
    const scale = ctx.metrics.line / 20;
    _ = try column_begin(ctx, src, .{ .width = .grow });
    defer column_end(ctx);
    if (pixel) {
        _ = try element.box_begin(ctx, @src(), .{ .height = .{ .fixed = @round(14 * scale) } });
        ctx.close();
    }
    _ = try row_begin(ctx, @src(), .{
        .width = .grow,
        .height = if (pixel) .{ .fixed = 24 * scale } else .fit,
        .align_y = .center,
    });
    _ = try element.label(ctx, @src(), title, .{ .role = .bold, .color = .strong });
    row_end(ctx);
    try divider(ctx, @src(), .{});
    if (pixel) {
        const line: f32 = @floatFromInt(ctx.metrics.border(.thin));
        _ = try element.box_begin(ctx, @src(), .{
            .height = .{ .fixed = @max(0, @round(4 * scale - line)) },
        });
        ctx.close();
    }
}

pub const IconButtonOptions = struct {
    tip: []const u8 = "",
    accessible_label: ?[]const u8 = null,
    align_x: element.Align = .center,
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
    return icon_button_at(ctx, src, id, hit, icon, options);
}

/// The icon button of `icon_button` for an id and an interaction that the caller made, as the
/// element `IconButton.plain` does.
pub fn icon_button_at(
    ctx: *Context,
    src: SourceLocation,
    id: Id,
    hit: element.Interaction,
    icon: command.Icon,
    options: IconButtonOptions,
) Error!bool {
    std.debug.assert(icon != .none);
    const states = hit.states(options.on, options.disabled);
    const resolved = try element.resolve_hover(ctx, src, id, .icon, states);
    const side = element.ButtonSize.medium.height(&ctx.metrics);
    try element.styled_open(ctx, id, resolved, .{
        .width = side,
        .height = side,
        .align_x = options.align_x,
        .align_y = .center,
        .overlay_border = true,
        .tag = options.tag,
        .semantic = .button,
        .accessible_label = options.accessible_label orelse @tagName(icon),
    });
    try @import("tooltip.zig").Tooltip.new(id).text(options.tip).side(.below).show(ctx);
    _ = try element.label(ctx, src, icon.glyph(), .{
        .color = resolved.text(),
        .mods = resolved.focus_mark(&ctx.metrics),
        .icon = icon,
        .icon_size = .medium,
        .wrap = .none,
    });
    ctx.close();
    return hit.fired();
}

pub const ListItemOptions = struct {
    /// Height before UI scaling; cells fit their content.
    height: f32 = 32,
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
    return item(ctx, src, text, options, null);
}

pub fn menu_item(
    ctx: *Context,
    src: SourceLocation,
    text: []const u8,
    hint: []const u8,
    options: ListItemOptions,
) Error!bool {
    return item(ctx, src, text, options, hint);
}

fn item(
    ctx: *Context,
    src: SourceLocation,
    text: []const u8,
    options: ListItemOptions,
    hint: ?[]const u8,
) Error!bool {
    const id = try ctx.make_id(src, options.key);
    const hit = try element.interact(ctx, src, id, .{
        .disabled = options.disabled,
        .tab_index = options.tab_index,
    });
    const states = hit.states(options.selected, options.disabled);
    const resolved = try element.resolve_hover(ctx, src, id, .list, states);
    const pixel = ctx.metrics.unit == .pixel;
    const height = if (hint != null) 26 else options.height;
    try element.styled_open(ctx, id, resolved, .{
        .height = if (pixel) .{ .fixed = height * ctx.metrics.line / 20 } else .fit,
        .align_y = .center,
        .overlay_border = true,
        .padding = if (pixel) .none else .xs,
        .padding_x = if (pixel) if (hint != null) .row_gap else .md else null,
        .gap = if (pixel) .md else .sm,
        .width = .grow,
        .tag = options.tag,
        .semantic = .list_item,
        .accessible_label = text,
    });
    const mark = if (options.icon != .none)
        try element.label(ctx, src, options.icon.glyph(), .{
            .key = .{ .text = "icon" },
            .color = resolved.text(),
            .icon = options.icon,
            .wrap = .none,
        })
    else
        null;
    const title = try element.label(ctx, src, text, .{
        .color = if (options.disabled or hint == null) resolved.text() else .strong,
        .mods = resolved.focus_mark(&ctx.metrics),
        .wrap = .none,
    });
    if (mark) |icon| {
        if (text.len > 0) ctx.align_icon_to_label(icon, title);
    }
    if (hint) |key| {
        if (key.len != 0) {
            try spacer(ctx, @src(), .none);
            _ = try element.label(ctx, @src(), key, .{
                .role = .small,
                .color = if (options.disabled) .faint else .faint_text,
                .wrap = .none,
            });
        }
    }
    ctx.close();
    return hit.fired();
}

pub const ToggleOptions = struct {
    key: Key = .none,
    tag: []const u8 = "",
    disabled: bool = false,
    tab_index: u16 = 0,
    /// The switch uses these options. The checkbox keeps its own geometry.
    label_placement: enum(u8) { before, after } = .after,
    size: metrics.ControlSize = .default,
    hint: []const u8 = "",
};

/// A checked setting: its box and label share one pointer and keyboard target.
pub fn checkbox(
    ctx: *Context,
    src: SourceLocation,
    text: []const u8,
    on: *bool,
    options: ToggleOptions,
) Error!bool {
    const id = try ctx.make_id(src, options.key);
    const hit = try element.interact(ctx, src, id, .{
        .disabled = options.disabled,
        .tab_index = options.tab_index,
    });
    if (hit.fired()) on.* = !on.*;
    const pixel = ctx.metrics.unit == .pixel;
    try element.box_open(ctx, id, .{
        .tag = options.tag,
        .semantic = .toggle,
        .accessible_label = text,
        .states = hit.states(on.*, options.disabled),
        .align_y = .center,
        .gap = .toolbar_pad,
        .border = if (pixel and hit.ring) .thin else .none,
        .border_color = .focus,
        .overlay_border = true,
    });
    const side: element.Sizing = .{ .fixed = if (pixel) 14 * ctx.metrics.line / 20 else 1 };
    _ = try element.box_begin(ctx, @src(), .{
        .width = side,
        .height = side,
        .align_x = .center,
        .align_y = .center,
        .overlay_border = true,
        .radius = .checkbox,
        .fill = if (on.*) .accent else .input,
        .border = if (pixel) .thin else .none,
        .border_color = if (hit.hovered) .border_focus else .border,
    });
    if (on.*) _ = try element.label(ctx, @src(), command.Icon.check.glyph(), .{
        .icon = .check,
        .icon_size = .small,
        .color = .surface,
        .wrap = .none,
    });
    ctx.close();
    _ = try element.label(ctx, @src(), text, .{
        .color = if (options.disabled) .faint else if (hit.hovered) .text else .muted,
        .mods = .{ .underline = !pixel and hit.ring },
        .role = .small,
        .wrap = .none,
    });
    ctx.close();
    return hit.fired();
}

/// A switch with a label. A click, Enter or Space flips `on`; true when it flipped.
pub fn toggle(
    ctx: *Context,
    src: SourceLocation,
    text: []const u8,
    on: *bool,
    options: ToggleOptions,
) Error!bool {
    const id = try ctx.make_id(src, options.key);
    const hit = try element.interact(ctx, src, id, .{
        .disabled = options.disabled,
        .tab_index = options.tab_index,
    });
    const flipped = hit.fired();
    if (flipped) on.* = !on.*;
    var row = element.resolve(ctx, .subtle, .xs, hit.states(false, options.disabled));
    // The track paints the checked look; the switch owns the checked state.
    row.states.on = on.*;
    try element.styled_open(ctx, id, row, .{
        .overlay_border = true,
        .align_y = .center,
        .gap = .md,
        .tag = options.tag,
        .semantic = .toggle,
        .accessible_label = text,
    });
    if (options.hint.len > 0) try @import("tooltip.zig").Tooltip.new(id)
        .text(options.hint)
        .side(.below)
        .show(ctx);
    if (options.label_placement == .before) try switch_label(ctx, src, text, row);
    const track = element.resolve(ctx, .toggle, .none, .{
        .hover = hit.hovered,
        .on = on.*,
        .disabled = options.disabled,
    });
    const track_id = try ctx.make_id(src, .{ .text = "track" });
    const pixel = ctx.metrics.unit == .pixel;
    const scale = ctx.metrics.line / 20;
    const height: f32 = switch (options.size) {
        .compact => 16,
        .default => 20,
        .medium => 24,
        .large => 28,
    };
    try element.styled_open(ctx, track_id, track, .{
        .width = .{ .fixed = if (pixel) (2 * height - 4) * scale else 2 },
        .height = .{ .fixed = if (pixel) height * scale else 1 },
        .padding = .xs,
        .align_x = if (on.*) .end else .start,
        .align_y = .center,
    });
    const knob: element.Sizing = .{ .fixed = if (pixel) (height - 4) * scale else 1 };
    _ = try element.box_begin(ctx, @src(), .{
        .width = knob,
        .height = knob,
        .radius = .card,
        .fill = if (options.disabled) .faint else .strong,
    });
    ctx.close();
    ctx.close();
    if (options.label_placement == .after) try switch_label(ctx, src, text, row);
    ctx.close();
    return flipped;
}

fn switch_label(
    ctx: *Context,
    src: SourceLocation,
    text: []const u8,
    row: element.Resolved,
) Error!void {
    _ = try element.label(ctx, src, text, .{
        .color = row.text(),
        .mods = row.focus_mark(&ctx.metrics),
        .wrap = .none,
    });
}

pub const SegmentedOptions = struct {
    accessible_label: []const u8 = "",
    key: Key = .none,
    tag: []const u8 = "",
    disabled: bool = false,
    tab_index: u16 = 0,
    /// A pointer press does not choose a segment when false. Arrows still work.
    click: bool = true,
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
    // The frame takes focus, but must leave the press for the segment under the pointer.
    const hit = try element.interact(ctx, src, id, .{
        .disabled = options.disabled,
        .tab_index = options.tab_index,
        .click = false,
    });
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
    const frame = element.resolve(ctx, .segmented, .none, hit.states(false, options.disabled));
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
        const option_hit = try element.interact(ctx, src, option_id, .{
            .tab = null,
            .disabled = options.disabled,
            .click = options.click,
        });
        if (option_hit.clicked) selected.* = @intCast(index);
        const chosen = selected.* == index;
        const option_states = option_hit.states(chosen, options.disabled);
        const look = element.resolve(ctx, .segment, .xs, option_states);
        try element.styled_open(ctx, option_id, look, .{
            .padding = if (pixel) .none else .xs,
            .padding_x = if (pixel) .row_gap else null,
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
