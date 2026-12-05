//! Action menus with caller-owned visibility and selection. Each item names its parent index.

const std = @import("std");
const Button = @import("kit/button.zig");
const IconButton = @import("kit/icon_button.zig");
const command = @import("command.zig");
const component = @import("component.zig");
const context = @import("context.zig");
const element = @import("element.zig");
const id_file = @import("id.zig");
const KeyHint = @import("kit/key_hint.zig");
const layer = @import("layer.zig");
const metrics = @import("metrics.zig");
const popover = @import("kit/popover.zig");
const scroll = @import("scroll.zig");

const Context = context.Context;
const Error = context.Error;
const Id = id_file.Id;
const SourceLocation = std.lang.SourceLocation;
const assert = std.debug.assert;

pub const ITEMS_MAX = 256;
pub const SUBMENU_DEPTH_MAX = 3;
const CARD_INSET: metrics.Space = .menu_hover_inset;
const ROW_GAP: metrics.Space = .menu_row_gap;
const PANE_COUNT_MAX = SUBMENU_DEPTH_MAX + 1;
const QUERY_BYTES_MAX = 16;
const TYPE_TIMEOUT_MS = 600;

pub const Kind = union(enum) { action, separator, checked: bool, radio: bool, submenu };
pub const Item = struct {
    label: []const u8 = "",
    shortcut: []const u8 = "",
    tag: []const u8 = "",
    kind: Kind = .action,
    disabled: bool = false,
    /// Null: root. A non-null parent must precede this item and be a submenu.
    parent: ?u8 = null,
};

pub const MenuOptions = struct {
    key: id_file.Key = .none,
    tag: []const u8 = "",
    disabled: bool = false,
    tab_index: u16 = 0,
    side: popover.Side = .below,
    /// Null sizes the menu to its widest row, within the frame.
    width: ?f32 = null,
    /// For an anchored menu opened by a pointer, use this point instead of the anchor box.
    origin: ?metrics.Point = null,
};

pub const CloseCause = enum { escape, outside_press, picked, programmatic, focus_lost, tab };
pub const Result = struct {
    opened: bool = false,
    closed: ?CloseCause = null,
    picked: ?u32 = null,
    /// Only `dropdown_button` can fire its primary button independently of the menu.
    fired: bool = false,
};

pub const DropdownOptions = struct {
    menu: MenuOptions = .{},
    button: Button.Options = .{},
    trigger_tag: []const u8 = "",
};

const Pane = struct { parent: ?u8 = null, active: ?u8 = null };
comptime {
    assert(ITEMS_MAX == 1 + @as(u32, std.math.maxInt(u8)));
}
const State = struct {
    count: u8 = 0,
    panes: [PANE_COUNT_MAX]Pane = @splat(.{}),
    opener: Id = .none,
    origin: ?metrics.Point = null,
    query: [QUERY_BYTES_MAX]u8 = undefined,
    query_len: u8 = 0,
    query_deadline_ms: u64 = 0,

    fn top(state: *State) *Pane {
        assert(state.count > 0 and state.count <= PANE_COUNT_MAX);
        return &state.panes[state.count - 1];
    }
};

const Rows = struct {
    storage: [ITEMS_MAX]u8 = undefined,
    len: u32 = 0,

    fn collect(items: []const Item, parent: ?u8) Rows {
        assert(items.len <= ITEMS_MAX);
        var rows: Rows = .{};
        for (items, 0..) |item, index| {
            if (item.parent != parent) continue;
            rows.storage[rows.len] = @intCast(index);
            rows.len += 1;
        }
        return rows;
    }

    fn list(rows: *const Rows) []const u8 {
        return rows.storage[0..rows.len];
    }

    fn row_of(rows: *const Rows, index: ?u8) ?u32 {
        for (rows.list(), 0..) |candidate, row| {
            if (candidate == index) return @intCast(row);
        }
        return null;
    }
};

/// An anchored menu. `picked` is the original index, including for nested items.
pub fn menu(
    ctx: *Context,
    src: SourceLocation,
    anchor: Id,
    open: *bool,
    items: []const Item,
    options: MenuOptions,
) Error!Result {
    const id = try ctx.make_id(src, options.key);
    const state = try ctx.state(State, id, 0, .{});
    if (open.* and state.count == 0) state.origin = options.origin;
    const opener = if (ctx.focus == .none) anchor else ctx.focus;
    const owner: Owner = .{ .id = id, .anchor = anchor, .opener = opener };
    return draw(ctx, src, owner, open, items, options, state);
}

/// A right press (or Shift+F10 on the focused target) opens the menu at the target.
pub fn context_menu(
    ctx: *Context,
    src: SourceLocation,
    target: Id,
    open: *bool,
    items: []const Item,
    options: MenuOptions,
) Error!Result {
    const id = try ctx.make_id(src, options.key);
    const state = try ctx.state(State, id, 0, .{});
    if (!options.disabled) {
        if (context_press(ctx, src, target)) |point| {
            state.origin = point;
            state.count = 0;
            open.* = true;
        }
    }
    const owner: Owner = .{ .id = id, .anchor = target, .opener = target };
    return draw(ctx, src, owner, open, items, options, state);
}

/// The primary button fires `fired`; the adjacent caret opens and anchors the menu.
pub fn dropdown_button(
    ctx: *Context,
    src: SourceLocation,
    label: []const u8,
    open: *bool,
    items: []const Item,
    options: DropdownOptions,
) Error!Result {
    const anchor = try element.box_begin(ctx, src, .{ .key = options.menu.key, .gap = .xs });
    defer element.box_end(ctx);
    var primary = options.button;
    primary.disabled = primary.disabled or options.menu.disabled;
    const fired = try Button.draw(ctx, @src(), label, primary);
    const trigger = try IconButton.button(ctx, @src(), .chevron_down, .{
        .accessible_label = "Open menu",
        .tag = options.trigger_tag,
        .disabled = primary.disabled or primary.loading,
        .variant = primary.variant orelse .secondary,
        .size = primary.size orelse .default,
        .tab_index = options.menu.tab_index,
    });
    if (trigger) open.* = !open.*;
    var popup = options.menu;
    popup.disabled = primary.disabled or primary.loading;
    var result = try menu(ctx, @src(), anchor, open, items, popup);
    result.fired = fired;
    return result;
}

fn context_press(ctx: *Context, src: SourceLocation, id: Id) ?metrics.Point {
    const target = ctx.target_of(id) orelse return null;
    const events = ctx.frame_events();
    assert(events.len <= ctx.options.events_max);
    for (events) |*event| {
        if (ctx.match(event, target, src) != .yes) continue;
        const point = switch (event.data) {
            .mouse => |mouse| if (mouse.button == .right and mouse.action == .press)
                mouse.position
            else
                continue,
            .key => |key| if (key.code == .f10 and key.mods.eql(.{ .shift = true }))
                target.box.center()
            else
                continue,
            else => continue,
        };
        ctx.handle(event, src);
        return point;
    }
    return null;
}

const Owner = struct { id: Id, anchor: Id, opener: Id };

fn draw(
    ctx: *Context,
    src: SourceLocation,
    owner: Owner,
    open: *bool,
    items: []const Item,
    options: MenuOptions,
    state: *State,
) Error!Result {
    if (!open.* or options.disabled) return close(ctx, src, state, .programmatic, null);
    const anchor = ctx.box_of(owner.anchor) orelse {
        ctx.refresh(src);
        return .{};
    };
    validate(items);
    const opened = state.count == 0;
    if (opened) {
        state.opener = owner.opener;
        state.count = 1;
        state.panes[0] = .{ .active = step(items, null, null, .home) };
        state.query_len = 0;
        ctx.focus = owner.id;
        ctx.refresh(src);
    }
    assert(state.count <= PANE_COUNT_MAX);
    for (0..state.count) |level| {
        const pane = &state.panes[level];
        if (pane.parent) |parent| {
            if (!selectable(items, parent) or items[parent].kind != .submenu) {
                state.count = @intCast(level);
                break;
            }
        }
        if (pane.active) |active| {
            if (selectable(items, active) and items[active].parent == pane.parent) continue;
        }
        pane.active = step(items, pane.parent, null, .home);
    }
    if (!opened) {
        if (input(ctx, src, owner.id, state, anchor, items)) |result| {
            open.* = false;
            return result;
        }
    }
    const frame = ctx.metrics.size;
    const row_height = ctx.metrics.control_height(.default);
    const padding: f32 = @floatFromInt(element.box_padding(&ctx.metrics, CARD_INSET, .thin));
    if (frame.width <= 0 or frame.height < row_height + 2 * padding) return .{ .opened = opened };
    const style: PaneStyle = .{
        .options = options,
        .layer = popover.popup_layer(ctx),
        .row_height = row_height,
        .padding = padding,
        .force_reveal = moved_key(ctx),
    };
    const origin = if (state.origin) |point| metrics.Rect{ .x = point.x, .y = point.y } else anchor;
    var next_anchor = origin;
    for (0..PANE_COUNT_MAX) |level| {
        if (level >= state.count) break;
        const result = try draw_pane(ctx, src, owner.id, state, items, level, next_anchor, style);
        if (result.picked) |index| {
            open.* = false;
            return close(ctx, src, state, .picked, index);
        }
        next_anchor = result.child_anchor orelse {
            if (state.count > level + 1) state.count = @intCast(level + 1);
            break;
        };
    }
    return .{ .opened = opened };
}

fn validate(items: []const Item) void {
    assert(items.len <= ITEMS_MAX);
    for (items, 0..) |item, index| {
        var parent = item.parent;
        for (0..SUBMENU_DEPTH_MAX) |_| {
            const next = parent orelse break;
            assert(next < index and items[next].kind == .submenu);
            parent = items[next].parent;
        }
        assert(parent == null);
    }
}

fn close(
    ctx: *Context,
    src: SourceLocation,
    state: *State,
    cause: CloseCause,
    picked: ?u32,
) Result {
    if (state.count == 0) return .{};
    ctx.focus = state.opener;
    state.* = .{};
    ctx.refresh(src);
    return .{ .closed = cause, .picked = picked };
}

fn input(
    ctx: *Context,
    src: SourceLocation,
    id: Id,
    state: *State,
    anchor: metrics.Rect,
    items: []const Item,
) ?Result {
    const events = ctx.frame_events();
    assert(events.len <= ctx.options.events_max);
    for (events) |*event| {
        if (event.handled) continue;
        switch (event.data) {
            .mouse => |mouse| {
                if (mouse.action != .press) continue;
                if (state.origin == null and anchor.contains(mouse.position)) continue;
                if (pane_at(ctx, id, state, mouse.position) != null) continue;
                ctx.drop_presses(src);
                return close(ctx, src, state, .outside_press, null);
            },
            .focus_lost => return close(ctx, src, state, .focus_lost, null),
            .key => |key| {
                if (ctx.focus != id or key.mods.ctrl or key.mods.alt or key.mods.super) continue;
                if (key.code == .tab) return close(ctx, src, state, .tab, null);
                const pane = state.top();
                switch (key.code) {
                    .up, .down, .home, .end => {
                        pane.active = step(items, pane.parent, pane.active, key.code);
                        state.query_len = 0;
                    },
                    .right => if (pane.active) |index| open_child(state, items, index),
                    .left, .escape => {
                        if (state.count > 1) {
                            state.count -= 1;
                            state.query_len = 0;
                        } else if (key.code == .escape) {
                            ctx.handle(event, src);
                            return close(ctx, src, state, .escape, null);
                        }
                    },
                    .enter, .codepoint => {
                        if (key.code == .enter or key.codepoint == ' ') {
                            if (pane.active) |index| {
                                if (items[index].kind == .submenu) {
                                    open_child(state, items, index);
                                } else {
                                    ctx.handle(event, src);
                                    return close(ctx, src, state, .picked, index);
                                }
                            }
                        } else if (key.codepoint >= '!' and key.codepoint < 0x7f) {
                            type_ahead(state, items, @intCast(key.codepoint), ctx.now_ms);
                        } else continue;
                    },
                    else => continue,
                }
                ctx.handle(event, src);
                ctx.refresh(src);
            },
            else => {},
        }
    }
    return null;
}

fn selectable(items: []const Item, index: u32) bool {
    return index < items.len and !items[index].disabled and items[index].kind != .separator;
}

fn step(
    items: []const Item,
    parent: ?u8,
    from: ?u8,
    direction: @import("event.zig").KeyCode,
) ?u8 {
    assert(items.len <= ITEMS_MAX);
    const count: u32 = @intCast(items.len);
    if (count == 0) return null;
    const backwards = direction == .up or direction == .end;
    const start: u32 = switch (direction) {
        .home => count - 1,
        .end => 0,
        .up => from orelse 0,
        .down => from orelse count - 1,
        else => unreachable,
    };
    for (1..count + 1) |offset| {
        const distance: u32 = @intCast(offset);
        const index = (if (backwards) start + count - distance else start + distance) % count;
        if (items[index].parent == parent and selectable(items, index)) return @intCast(index);
    }
    return null;
}

fn type_ahead(state: *State, items: []const Item, letter: u8, now_ms: u64) void {
    if (now_ms >= state.query_deadline_ms or state.query_len == QUERY_BYTES_MAX) {
        state.query_len = 0;
    }
    const pane = state.top();
    const lower = std.ascii.toLower(letter);
    state.query[state.query_len] = lower;
    state.query_len += 1;
    state.query_deadline_ms = now_ms +| TYPE_TIMEOUT_MS;
    if (prefix(items, pane.*, state.query[0..state.query_len])) |index| {
        pane.active = index;
    } else {
        // A repeated letter that is not a longer match cycles through the matching rows.
        state.query[0] = lower;
        state.query_len = 1;
        pane.active = prefix(items, pane.*, state.query[0..1]) orelse pane.active;
    }
}

fn prefix(items: []const Item, pane: Pane, query: []const u8) ?u8 {
    assert(items.len <= ITEMS_MAX and query.len <= QUERY_BYTES_MAX);
    const count: u32 = @intCast(items.len);
    const start: u32 = pane.active orelse count -| 1;
    for (1..count + 1) |offset| {
        const distance: u32 = @intCast(offset);
        const index = (start + distance) % count;
        const item = items[index];
        if (!selectable(items, index) or item.parent != pane.parent) continue;
        if (item.label.len < query.len) continue;
        if (std.ascii.eqlIgnoreCase(item.label[0..query.len], query)) return @intCast(index);
    }
    return null;
}

fn open_child(state: *State, items: []const Item, index: u8) void {
    if (items[index].kind != .submenu or state.count == PANE_COUNT_MAX) return;
    const active = step(items, index, null, .home) orelse return;
    state.panes[state.count] = .{ .parent = index, .active = active };
    state.count += 1;
    state.query_len = 0;
}

fn card_source() SourceLocation {
    return @src();
}

fn pane_key(id: Id, level: usize) id_file.Key {
    assert(level < PANE_COUNT_MAX);
    const child = id_file.make(id, card_source(), .{ .number = level });
    return .{ .number = @backingInt(child) };
}

fn pane_at(ctx: *const Context, owner: Id, state: *const State, point: metrics.Point) ?usize {
    const scope = ctx.scope.items;
    const parent = if (scope.len == 0) .none else scope[scope.len - 1];
    assert(state.count <= PANE_COUNT_MAX);
    for (0..state.count) |offset| {
        const level = state.count - 1 - offset;
        const id = id_file.make(parent, card_source(), pane_key(owner, level));
        const box = ctx.box_of(id) orelse continue;
        if (box.contains(point)) return level;
    }
    return null;
}

const PaneStyle = struct {
    options: MenuOptions,
    layer: layer.Layer,
    row_height: f32,
    padding: f32,
    force_reveal: bool,
};

const PaneResult = struct { child_anchor: ?metrics.Rect = null, picked: ?u32 = null };

fn draw_pane(
    ctx: *Context,
    src: SourceLocation,
    owner: Id,
    state: *State,
    items: []const Item,
    level: usize,
    anchor: metrics.Rect,
    style: PaneStyle,
) Error!PaneResult {
    assert(level < state.count);
    const pane = &state.panes[level];
    const rows = Rows.collect(items, pane.parent);
    const frame = ctx.metrics.size;
    const width = style.options.width orelse natural_width(ctx, items, rows.list(), style.padding);
    assert(std.math.isFinite(width) and width > 0);
    const row_gap = ctx.metrics.gap(ROW_GAP);
    const pitch = style.row_height + row_gap;
    const available = @floor((frame.height - 2 * style.padding + row_gap) / pitch);
    const row_limit: u16 = @intFromFloat(@min(available, ITEMS_MAX));
    const visible: u16 = @intCast(@min(row_limit, @max(1, rows.len)));
    const gaps: f32 = @floatFromInt(visible -| 1);
    const size: metrics.Size = .{
        .width = @min(frame.width, width),
        .height = style.row_height * @as(f32, @floatFromInt(visible)) +
            gaps * row_gap + 2 * style.padding,
    };
    const side: popover.Side = if (level == 0) style.options.side else .right;
    const origin = popover.position(frame, anchor, size, side);
    const pointer_level = pane_at(ctx, owner, state, ctx.pointer);
    const card = try layer.Overlay.new()
        .layer(style.layer)
        .origin(origin)
        .shadow(true)
        .card(.{
            .key = pane_key(owner, level),
            .tag = if (level == 0) style.options.tag else "",
            .semantic = .menu,
            .direction = .column,
            .width = .{ .fixed = size.width },
            .height = .{ .fixed = size.height },
            .padding = CARD_INSET,
            .fill = .raised,
            .border = .thin,
            .radius = .card,
            .clip_x = true,
            .clip_y = true,
        })
        .begin(ctx, card_source());
    defer layer.Overlay.end(ctx);
    if (pointer_level == level) {
        if (ctx.target_of(card)) |target| {
            if (ctx.take_focus(target)) ctx.focus = owner;
        }
    }
    const window = try scroll.scroll_list_begin(ctx, @src(), rows.len, .{
        .rows = visible,
        .row_height = style.row_height,
        .gap = ROW_GAP,
        .reveal = rows.row_of(pane.active),
        .force_reveal = style.force_reveal,
    });
    defer scroll.scroll_list_end(ctx);
    assert(window.end <= rows.len);
    var result: PaneResult = .{};
    for (window.first..window.end) |row| {
        const index = rows.storage[row];
        const can_click = pointer_level == level;
        if (try draw_row(ctx, src, items[index], index, pane.active, style.row_height, can_click)) {
            if (items[index].kind != .submenu) return .{ .picked = index };
            state.count = @intCast(level + 1);
            pane.active = index;
            open_child(state, items, index);
            ctx.refresh(src);
        }
        if (level + 1 < state.count and state.panes[level + 1].parent == index) {
            const offset: f32 = @floatFromInt(row - window.first);
            result.child_anchor = .{
                .x = origin.x,
                .y = origin.y + style.padding + offset * pitch,
                .width = size.width,
                .height = style.row_height,
            };
        }
    }
    return result;
}

fn moved_key(ctx: *Context) bool {
    const events = ctx.frame_events();
    assert(events.len <= ctx.options.events_max);
    for (events) |input_event| {
        if (!input_event.handled or input_event.data != .key) continue;
        switch (input_event.data.key.code) {
            .up, .down, .home, .end, .codepoint, .right => return true,
            else => {},
        }
    }
    return false;
}

fn natural_width(ctx: *Context, items: []const Item, indices: []const u8, inset: f32) f32 {
    assert(indices.len <= ITEMS_MAX);
    var width = if (ctx.metrics.unit == .pixel) 6 * ctx.metrics.line else 12;
    const padding: f32 = @floatFromInt(ctx.metrics.space(.sm));
    const marks = 2 * mark_width(ctx) + 4 * padding;
    for (indices) |index| {
        const item = items[index];
        if (item.kind == .separator) continue;
        const label = ctx.text_size(.ui, item.label).width;
        const shortcut = ctx.text_size(.mono, item.shortcut).width;
        width = @max(width, label + shortcut + marks + 2 * inset);
    }
    return width;
}

fn mark_width(ctx: *const Context) f32 {
    return if (ctx.metrics.unit == .pixel) ctx.metrics.line else 1;
}

fn draw_row(
    ctx: *Context,
    src: SourceLocation,
    item: Item,
    index: u8,
    active: ?u8,
    height: f32,
    can_click: bool,
) Error!bool {
    const marker: command.Icon = switch (item.kind) {
        .checked => |enabled| if (enabled) .check else .none,
        .radio => |enabled| if (enabled) .circle_check else .none,
        else => .none,
    };
    const id = try ctx.make_id(@src(), .{ .number = index });
    if (item.kind == .separator) {
        try element.box_open(ctx, id, .{
            .tag = item.tag,
            .width = .grow,
            .height = .{ .fixed = height },
            .align_y = .center,
        });
        defer ctx.close();
        try component.divider(ctx, @src(), .{});
        return false;
    }
    var hovered = false;
    var picked = false;
    if (can_click and !item.disabled) {
        if (ctx.target_of(id)) |target| {
            hovered = ctx.hovered(target);
            picked = element.clicked(ctx, src, target);
        }
    }
    const look = element.resolve(ctx, .menu_item, .xs, .{
        .hover = hovered,
        .on = index == active,
        .disabled = item.disabled,
    });
    try element.styled_open(ctx, id, look, .{
        .tag = item.tag,
        .accessible_label = item.label,
        .semantic = switch (item.kind) {
            .checked => .checkbox,
            .radio => .radio,
            else => .menu_item,
        },
        .width = .grow,
        .height = .{ .fixed = height },
        .gap = .xs,
        .padding_x = .sm,
        .align_y = .center,
        .clip_x = true,
    });
    defer ctx.close();
    try draw_mark(ctx, @src(), marker, look.text());
    _ = try element.label(ctx, @src(), item.label, .{ .color = look.text(), .wrap = .none });
    try component.spacer(ctx, @src(), .none);
    if (item.shortcut.len != 0) {
        try KeyHint.put(ctx, @src(), item.shortcut, .{ .disabled = item.disabled });
    }
    if (item.kind == .submenu) try draw_mark(ctx, @src(), .chevron_right, look.text());
    return picked;
}

fn draw_mark(
    ctx: *Context,
    src: SourceLocation,
    icon: command.Icon,
    ink: command.ColorToken,
) Error!void {
    _ = try element.box_begin(ctx, src, .{ .width = .{ .fixed = mark_width(ctx) } });
    defer element.box_end(ctx);
    if (icon != .none) _ = try element.label(ctx, @src(), icon.glyph(), .{
        .color = ink,
        .icon = icon,
        .icon_size = .small,
        .wrap = .none,
    });
}
