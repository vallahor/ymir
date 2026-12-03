//! A disclosure: a header that toggles the caller's open flag, and a body drawn only while it
//! is open. `Collapsible.accordion(flags)` reads a set of headers first, so that in single
//! mode opening one closes the others.
//! `if ((try Collapsible.new("Details", &open).begin(ctx, @src())).open)`, the body, then
//! `Collapsible.end(ctx)`.

const std = @import("std");
const animation = @import("../animation.zig");
const command = @import("../command.zig");
const context = @import("../context.zig");
const element = @import("../element.zig");
const metrics = @import("../metrics.zig");
const style = @import("../style.zig");
const id_file = @import("../id.zig");

const Collapsible = @This();
const Context = context.Context;
const Error = context.Error;
const Key = id_file.Key;
const Source = std.lang.SourceLocation;
const assert = std.debug.assert;
const MOTION_MS = 120;
pub const ITEMS_MAX = 32;

pub const Icons = struct { closed: command.Icon, open: command.Icon };
pub const Motion = enum { instant, reveal };
pub const Mode = enum(u8) { single, multiple };
pub const Result = struct { open: bool, changed: bool };

// The flag lives for the statement that draws the disclosure.
title: []const u8,
open: *bool,
options: Options,

const Options = struct {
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

pub fn new(title: []const u8, open: *bool) Collapsible {
    return .{ .title = title, .open = open, .options = .{} };
}

pub fn key(disclosure: Collapsible, value: Key) Collapsible {
    var next = disclosure;
    next.options.key = value;
    return next;
}

pub fn tag(disclosure: Collapsible, value: []const u8) Collapsible {
    var next = disclosure;
    next.options.tag = value;
    return next;
}

pub fn disabled(disclosure: Collapsible, value: bool) Collapsible {
    var next = disclosure;
    next.options.disabled = value;
    return next;
}

pub fn tab_index(disclosure: Collapsible, value: u16) Collapsible {
    var next = disclosure;
    next.options.tab_index = value;
    return next;
}

pub fn width(disclosure: Collapsible, value: element.Sizing) Collapsible {
    var next = disclosure;
    next.options.width = value;
    return next;
}

pub fn size(disclosure: Collapsible, value: metrics.ControlSize) Collapsible {
    var next = disclosure;
    next.options.size = value;
    return next;
}

/// Icons for the closed and open header in place of the turning chevron.
pub fn icons(disclosure: Collapsible, value: Icons) Collapsible {
    var next = disclosure;
    next.options.icons = value;
    return next;
}

pub fn motion(disclosure: Collapsible, value: Motion) Collapsible {
    var next = disclosure;
    next.options.motion = value;
    return next;
}

/// Opens the body only when the flag is true after the input. Call `end` only for an open
/// body.
pub fn begin(disclosure: Collapsible, ctx: *Context, src: Source) Error!Result {
    const options = disclosure.options;
    const open = disclosure.open;
    const id = try ctx.make_id(src, options.key);
    const header_id = try ctx.make_id(@src(), options.key);
    const hit = try element.interact(ctx, src, header_id, .{
        .disabled = options.disabled,
        .tab_index = options.tab_index,
    });
    if (hit.fired()) open.* = !open.*;
    const header: Header = .{ .id = hit.id, .states = hit.states(false, options.disabled) };
    try draw_section(ctx, id, disclosure.title, header, open.*, options);
    return .{ .open = open.*, .changed = hit.fired() };
}

/// Closes an open body and its section.
pub fn end(ctx: *Context) void {
    ctx.close();
    ctx.close();
    ctx.close();
}

/// A set of disclosures over the caller's flags; in single mode give at most one open flag.
pub fn accordion(open: []bool) Accordion {
    assert(open.len <= ITEMS_MAX);
    return .{ .open = open, .options = .{} };
}

pub const Accordion = struct {
    // The flags live for the statement that begins the accordion.
    open: []bool,
    options: AccordionOptions,

    const AccordionOptions = struct {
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

    pub fn key(group: Accordion, value: Key) Accordion {
        var next = group;
        next.options.key = value;
        return next;
    }

    pub fn tag(group: Accordion, value: []const u8) Accordion {
        var next = group;
        next.options.tag = value;
        return next;
    }

    pub fn disabled(group: Accordion, value: bool) Accordion {
        var next = group;
        next.options.disabled = value;
        return next;
    }

    /// The first header's tab index; each next header takes the next index.
    pub fn tab_index(group: Accordion, value: u16) Accordion {
        assert(value <= std.math.maxInt(u16) - ITEMS_MAX);
        var next = group;
        next.options.tab_index = value;
        return next;
    }

    pub fn mode(group: Accordion, value: Mode) Accordion {
        var next = group;
        next.options.mode = value;
        return next;
    }

    pub fn width(group: Accordion, value: element.Sizing) Accordion {
        var next = group;
        next.options.width = value;
        return next;
    }

    pub fn size(group: Accordion, value: metrics.ControlSize) Accordion {
        var next = group;
        next.options.size = value;
        return next;
    }

    pub fn bordered(group: Accordion, value: bool) Accordion {
        var next = group;
        next.options.bordered = value;
        return next;
    }

    /// One flag per item: true makes that header inert.
    pub fn disabled_items(group: Accordion, value: []const bool) Accordion {
        var next = group;
        next.options.disabled_items = value;
        return next;
    }

    pub fn icons(group: Accordion, value: Icons) Accordion {
        var next = group;
        next.options.icons = value;
        return next;
    }

    pub fn motion(group: Accordion, value: Motion) Accordion {
        var next = group;
        next.options.motion = value;
        return next;
    }

    /// Reads every header before any body draws. Draw each item with `Headers.item` in
    /// order, then call `Accordion.end`.
    pub fn begin(group: Accordion, ctx: *Context, src: Source) Error!Headers {
        const options = group.options;
        const open = group.open;
        if (options.disabled_items) |flags| assert(flags.len == open.len);
        _ = try element.box_begin(ctx, src, .{
            .key = options.key,
            .tag = options.tag,
            .semantic = .group,
            .width = options.width,
            .direction = .column,
            .border = if (options.bordered) .thin else .none,
            .radius = .group,
        });
        var headers: Headers = .{
            .count = @intCast(open.len),
            .size = options.size,
            .icons = options.icons,
            .motion = options.motion,
        };
        for (open, 0..) |*flag, index| {
            const id = try ctx.make_id(@src(), .{ .number = index });
            const off = if (options.disabled_items) |flags| flags[index] else false;
            const inert = off or options.disabled;
            const hit = try element.interact(ctx, src, id, .{
                .disabled = inert,
                .tab_index = options.tab_index + @as(u16, @intCast(index)),
            });
            headers.headers[index] = .{ .id = id, .states = hit.states(false, inert) };
            if (!hit.fired()) continue;
            if (!flag.* and options.mode == .single) @memset(open, false);
            flag.* = !flag.*;
            headers.toggled = @intCast(index);
        }
        return headers;
    }

    pub fn end(ctx: *Context) void {
        element.box_end(ctx);
    }
};

const Header = struct { id: id_file.Id, states: style.States };

/// The headers an accordion read this frame.
pub const Headers = struct {
    /// Last item toggled this frame. In single mode, opening it closes any open peer.
    toggled: ?u32 = null,
    count: u32,
    headers: [ITEMS_MAX]Header = undefined,
    size: metrics.ControlSize,
    icons: ?Icons,
    motion: Motion,

    /// `open`: the item's flag after `Accordion.begin`. End an open item with
    /// `Collapsible.end`; a closed item needs no end call.
    pub fn item(
        headers: *const Headers,
        ctx: *Context,
        src: Source,
        index: u32,
        title: []const u8,
        open: bool,
        item_tag: []const u8,
    ) Error!bool {
        assert(index < headers.count);
        const section = try ctx.make_id(src, .{ .number = index });
        try draw_section(ctx, section, title, headers.headers[index], open, .{
            .tag = item_tag,
            .size = headers.size,
            .icons = headers.icons,
            .motion = headers.motion,
        });
        return open;
    }
};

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
    const icon: command.Icon = if (options.icons) |pair|
        (if (open) pair.open else pair.closed)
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
