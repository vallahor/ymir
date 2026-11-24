//! A disclosure header and body, and a group that coordinates a set of disclosures.

const std = @import("std");
const animation = @import("animation.zig");
const command = @import("command.zig");
const context = @import("context.zig");
const element = @import("element.zig");
const metrics = @import("metrics.zig");
const style = @import("style.zig");
const id_file = @import("id.zig");

const Context = context.Context;
const Error = context.Error;
const Key = id_file.Key;
const SourceLocation = std.lang.SourceLocation;
const assert = std.debug.assert;
const MOTION_MS = 120;
pub const ITEMS_MAX = 32;

pub const Icons = struct { closed: command.Icon, open: command.Icon };
pub const Motion = enum { instant, reveal };

pub const Options = struct {
    key: Key = .none,
    tag: []const u8 = "",
    disabled: bool = false,
    tab_index: u16 = 0,
    width: element.Sizing = .grow,
    size: metrics.ControlSize = .medium,
    icons: ?Icons = null,
    /// Reveal the body in pixels. Closing, cell layout and reduced motion are instant.
    motion: Motion = .instant,
};

pub const Result = struct { open: bool, changed: bool };

/// Opens the body only when `open` is true after the input. End only an open body.
pub fn collapsible_begin(
    ctx: *Context,
    src: SourceLocation,
    title: []const u8,
    open: *bool,
    options: Options,
) Error!Result {
    const id = try ctx.make_id(src, options.key);
    const header_id = try ctx.make_id(@src(), options.key);
    const hit = try element.interact(ctx, src, header_id, .{
        .disabled = options.disabled,
        .tab_index = options.tab_index,
    });
    if (hit.fired()) open.* = !open.*;
    try draw(ctx, id, title, hit, open.*, options);
    return .{ .open = open.*, .changed = hit.fired() };
}

/// Closes an open body and its containing section.
pub fn collapsible_end(ctx: *Context) void {
    ctx.close();
    ctx.close();
    ctx.close();
}

pub const Mode = enum(u8) { single, multiple };

pub const AccordionOptions = struct {
    key: Key = .none,
    tag: []const u8 = "",
    disabled: bool = false,
    tab_index: u16 = 0,
    mode: Mode = .single,
    width: element.Sizing = .grow,
    size: metrics.ControlSize = .medium,
    bordered: bool = false,
    disabled_items: ?[]const bool = null,
    icons: ?Icons = null,
    motion: Motion = .instant,
};

const Header = struct { id: id_file.Id, states: style.States };

pub const Accordion = struct {
    /// Last section toggled this frame. In single mode, opening it closes any open peer.
    toggled: ?u32 = null,
    count: u32,
    headers: [ITEMS_MAX]Header = undefined,
    size: metrics.ControlSize,
    icons: ?Icons,
    motion: Motion,
};

/// Reads every header before any body draws. In single mode, give at most one open flag.
/// Call `accordion_item_begin` in order for each flag, then call `accordion_end`.
pub fn accordion_begin(
    ctx: *Context,
    src: SourceLocation,
    open: []bool,
    options: AccordionOptions,
) Error!Accordion {
    assert(open.len <= ITEMS_MAX);
    if (options.disabled_items) |flags| assert(flags.len == open.len);
    assert(options.tab_index <= std.math.maxInt(u16) - ITEMS_MAX);
    _ = try element.box_begin(ctx, src, .{
        .key = options.key,
        .tag = options.tag,
        .semantic = .group,
        .width = options.width,
        .direction = .column,
        .border = if (options.bordered) .thin else .none,
        .radius = .group,
    });
    var accordion: Accordion = .{
        .count = @intCast(open.len),
        .size = options.size,
        .icons = options.icons,
        .motion = options.motion,
    };
    for (open, 0..) |*flag, index| {
        const id = try ctx.make_id(@src(), .{ .number = index });
        const off = if (options.disabled_items) |flags| flags[index] else false;
        const disabled = off or options.disabled;
        const hit = try element.interact(ctx, src, id, .{
            .disabled = disabled,
            .tab_index = options.tab_index + @as(u16, @intCast(index)),
        });
        accordion.headers[index] = .{ .id = id, .states = hit.states(false, disabled) };
        if (!hit.fired()) continue;
        if (!flag.* and options.mode == .single) @memset(open, false);
        flag.* = !flag.*;
        accordion.toggled = @intCast(index);
    }
    return accordion;
}

/// `open` is the flag for this index after `accordion_begin`. End open items with
/// `collapsible_end`; closed items need no end call.
pub fn accordion_item_begin(
    ctx: *Context,
    src: SourceLocation,
    accordion: *const Accordion,
    index: u32,
    title: []const u8,
    open: bool,
    tag: []const u8,
) Error!bool {
    assert(index < accordion.count);
    const section = try ctx.make_id(src, .{ .number = index });
    const header = accordion.headers[index];
    try draw_section(ctx, section, title, header, open, .{
        .tag = tag,
        .size = accordion.size,
        .icons = accordion.icons,
        .motion = accordion.motion,
    });
    return open;
}

pub const accordion_end = element.box_end;

fn draw(
    ctx: *Context,
    id: id_file.Id,
    title: []const u8,
    hit: element.Interaction,
    open: bool,
    options: Options,
) Error!void {
    const header: Header = .{ .id = hit.id, .states = hit.states(false, options.disabled) };
    try draw_section(ctx, id, title, header, open, options);
}

fn draw_section(
    ctx: *Context,
    id: id_file.Id,
    title: []const u8,
    header: Header,
    open: bool,
    options: Options,
) Error!void {
    try element.box_open(ctx, id, .{ .direction = .column, .width = options.width });
    const pixel = ctx.metrics.unit == .pixel;
    var states = header.states;
    states.on = open;
    var look = element.resolve(ctx, .subtle, .none, states);
    if (pixel and states.focus) look.border = .focus;
    try element.styled_open(ctx, header.id, look, .{
        .tag = options.tag,
        .semantic = .toggle,
        .accessible_label = title,
        .width = .grow,
        .height = .{ .fixed = ctx.metrics.control_height(options.size) },
        .padding_x = .md,
        .align_y = .center,
        .overlay_border = true,
        .gap = .sm,
    });
    const reveal = pixel and options.motion == .reveal;
    const part = if (options.icons == null or reveal)
        try animation.fade(ctx, @src(), header.id, 0, open, MOTION_MS)
    else
        0;
    const icon: command.Icon = if (options.icons) |icons|
        (if (open) icons.open else icons.closed)
    else if (!pixel and part >= 0.5) .chevron_down else .chevron_right;
    const mark = try element.label(ctx, @src(), icon.glyph(), .{
        .icon = icon,
        .icon_size = .small,
        .rotation = if (options.icons == null) part * (std.math.pi / 2.0) else 0,
        .color = look.text(),
        .wrap = .none,
    });
    const caption = try element.label(ctx, @src(), title, .{
        .color = look.text(),
        .mods = look.focus_mark(&ctx.metrics),
        .wrap = .none,
    });
    if (icon != .none and title.len > 0) ctx.align_icon_to_label(mark, caption);
    ctx.close();
    if (!open) {
        ctx.close();
        return;
    }
    try body_begin(ctx, if (reveal) part else 1);
}

fn body_begin(ctx: *Context, part: f32) Error!void {
    assert(part >= 0);
    assert(part <= 1);
    const viewport = try ctx.make_id(@src(), .none);
    const content = try ctx.make_id(@src(), .none);
    const natural = if (ctx.box_of(content)) |box| box.height else 0;
    // Clay treats a zero maximum as unbounded. A subpixel minimum keeps the body clipped.
    const height = @max(1.0 / 1024.0, natural * part);
    try element.box_open(ctx, viewport, .{
        .direction = .column,
        .width = .grow,
        .height = if (part < 1) .{ .fixed = height } else .fit,
        .clip_y = part < 1,
    });
    errdefer ctx.close();
    try element.box_open(ctx, content, .{
        .direction = .column,
        .width = .grow,
        .padding = .md,
        .gap = .sm,
    });
}
