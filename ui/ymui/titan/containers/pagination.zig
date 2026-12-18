//! Bounded page links for a caller-controlled, zero-based page index.

const std = @import("std");
const context = @import("ymui").context;
const element = @import("ymui").element;
const metrics = @import("ymui").metrics;
const Icon = @import("ymui").command.Icon;
const Key = @import("ymui").id.Key;
const Context = context.Context;
const Error = context.Error;
const SourceLocation = std.lang.SourceLocation;

pub const VISIBLE_MAX = 9;
const NUMBER_BYTES_MAX = 10;
const TAG_BYTES_MAX = 80;

pub const PaginationOptions = struct {
    key: Key = .none,
    tag: []const u8 = "",
    disabled: bool = false,
    tab_index: u16 = 0,
    visible: u8 = 5,
    compact: bool = false,
    size: metrics.ControlSize = .medium,
};

/// Use Left/Right or Home/End from one tab stop, or click a page or an arrow. An out-of-range
/// page displays as the last page; only input changes it. Empty pagination has no tab stop.
/// For short tags, children use `TAG.previous`, `TAG.next` and `TAG.N` (zero-based).
pub fn pagination(
    ctx: *Context,
    src: SourceLocation,
    page: *u32,
    count: u32,
    options: PaginationOptions,
) Error!bool {
    std.debug.assert(options.visible > 0);
    std.debug.assert(options.visible <= VISIBLE_MAX);
    const before = page.*;
    const last = count -| 1;
    const current = @min(before, last);
    const id = try ctx.make_id(src, options.key);
    const group = try element.interact(ctx, src, id, .{
        .disabled = options.disabled or count <= 1,
        .tab_index = options.tab_index,
        .tab = .field,
        .click = false,
    });
    try element.box_open(ctx, id, .{
        .tag = options.tag,
        .semantic = .group,
        .accessible_label = "Pagination",
        .align_y = .center,
        .gap = .xs,
    });
    defer ctx.close();
    if (count == 0) return false;
    const visible = if (options.compact) 0 else @min(count, options.visible);
    const start = @min(current -| @divFloor(visible, 2), count - visible);
    const previous_id = try ctx.make_id(@src(), .none);
    const next_id = try ctx.make_id(@src(), .none);
    const previous = try pointer(ctx, src, previous_id, options.disabled or current == 0);
    const next = try pointer(ctx, src, next_id, options.disabled or current == last);
    if (previous.clicked) page.* = current - 1;
    if (next.clicked) page.* = current + 1;
    var links: [VISIBLE_MAX]element.Interaction = undefined;
    for (start..start + visible, links[0..visible]) |index, *hit| {
        const link_id = try ctx.make_id(@src(), .{ .number = index });
        hit.* = try pointer(ctx, src, link_id, options.disabled);
        if (hit.clicked) page.* = @intCast(index);
    }
    if (group.focused) read_keys(ctx, src, page, last);
    const selected = @min(page.*, last);
    try draw(ctx, previous, "Previous page", "previous", .chevron_left, .{
        .disabled = options.disabled or selected == 0,
    }, options);
    if (options.compact) {
        var buffer: [2 * NUMBER_BYTES_MAX + 3]u8 = undefined;
        const shown = selected + 1;
        const text = std.mem.print(&buffer, "{d} / {d}", .{ shown, count }) catch unreachable;
        try draw(ctx, .{ .id = try ctx.make_id(@src(), .none) }, text, "position", .none, .{
            .focus = group.ring,
            .disabled = options.disabled,
        }, options);
    }
    for (start..start + visible, links[0..visible]) |index, hit| {
        var number: [NUMBER_BYTES_MAX]u8 = undefined;
        var suffix: [NUMBER_BYTES_MAX]u8 = undefined;
        const text = std.mem.print(&number, "{d}", .{index + 1}) catch unreachable;
        const key = std.mem.print(&suffix, "{d}", .{index}) catch unreachable;
        try draw(ctx, hit, text, key, .none, .{
            .on = selected == index,
            .focus = group.ring and selected == index,
            .disabled = options.disabled,
        }, options);
    }
    try draw(ctx, next, "Next page", "next", .chevron_right, .{
        .disabled = options.disabled or selected == last,
    }, options);
    // The link IDs on this frame correspond to the previous geometry. Shift the window next.
    if (!options.compact and selected != current) ctx.refresh(src);
    return page.* != before;
}

fn pointer(
    ctx: *Context,
    src: SourceLocation,
    id: @import("ymui").id.Id,
    off: bool,
) Error!element.Interaction {
    return element.interact(ctx, src, id, .{ .disabled = off, .tab = null });
}

fn read_keys(ctx: *Context, src: SourceLocation, page: *u32, last: u32) void {
    for (ctx.frame_events()) |*event| {
        if (event.handled) continue;
        const key = switch (event.data) {
            .key => |key| key,
            else => continue,
        };
        if (!key.mods.is_none()) continue;
        const selection = @min(page.*, last);
        page.* = switch (key.code) {
            .left => selection -| 1,
            .right => @min(last, selection + 1),
            .home => 0,
            .end => last,
            else => continue,
        };
        ctx.handle(event, src);
    }
}

fn draw(
    ctx: *Context,
    hit: element.Interaction,
    text: []const u8,
    suffix: []const u8,
    icon: Icon,
    states: @import("ymui").style.States,
    options: PaginationOptions,
) Error!void {
    var appearance = states;
    appearance.hover = hit.hovered and !states.disabled;
    appearance.active = hit.pressed and !states.disabled;
    var look = element.resolve(ctx, .segment, .none, appearance);
    if (appearance.focus and ctx.metrics.unit == .pixel) {
        look.border = .focus;
        look.look.border = .focus;
    }
    var buffer: [TAG_BYTES_MAX]u8 = undefined;
    const tag = if (options.tag.len == 0)
        ""
    else
        std.mem.print(&buffer, "{s}.{s}", .{ options.tag, suffix }) catch "";
    const height = ctx.metrics.control_height(options.size);
    try element.styled_open(ctx, hit.id, look, .{
        .tag = tag,
        .semantic = if (options.compact and icon == .none) .status else .button,
        .accessible_label = text,
        .height = .{ .fixed = height },
        .width_min = if (ctx.metrics.unit == .pixel) height else 2,
        .padding_x = .sm,
        .align_x = .center,
        .align_y = .center,
        .overlay_border = true,
    });
    defer ctx.close();
    _ = try element.label(ctx, @src(), if (icon == .none) text else icon.glyph(), .{
        .icon = icon,
        .color = look.text(),
        .mods = look.focus_mark(&ctx.metrics),
        .wrap = .none,
    });
}
