//! An action menu on the chained elements: rows, separators, check and radio marks, shortcut
//! hints and nested submenus, each pane a card in the popup layer. The caller owns `open`.
//! Keys: Up and Down move with wrap, Home and End go to the ends, a letter moves to the next
//! row that starts with the typed text, Enter or Space picks, Right or a pointer that rests on
//! the row opens a submenu, Left and Escape close the deepest pane, and Tab closes the
//! menu. Disabled rows and separators are
//! skipped. A close returns the focus to the control that opened the menu.

const std = @import("std");
const Button = @import("../controls/kit_button.zig");
const IconButton = @import("../controls/icon_button.zig");
const KeyHint = @import("../controls/key_hint.zig");
const Popover = @import("popover.zig");
const command = @import("ymui").command;
const component = @import("ymui").component;
const context = @import("ymui").context;
const element_file = @import("ymui").element;
const elements = @import("ymui").elements;
const event_file = @import("ymui").event;
const id_file = @import("ymui").id;
const layer = @import("ymui").layer;
const metrics = @import("ymui").metrics;
const scroll = @import("ymui").scroll;
const Tooltip = @import("tooltip.zig").Tooltip;

const Menu = @This();

const Context = context.Context;
const Error = context.Error;
const Id = id_file.Id;
const SourceLocation = std.lang.SourceLocation;
const assert = std.debug.assert;

pub const ITEMS_MAX = 256;
pub const SUBMENU_DEPTH_MAX = 3;
/// Rule A11: row fills stay `menu_hover_inset` from the card edges and `menu_row_gap` apart.
const CARD_INSET: metrics.Space = .menu_hover_inset;
const ROW_GAP: metrics.Space = .menu_row_gap;
const PANE_COUNT_MAX = SUBMENU_DEPTH_MAX + 1;
const QUERY_BYTES_MAX = 16;
const TYPE_TIMEOUT_MS = 600;
/// The pointer rests on a submenu row this long before the submenu opens.
const OPEN_MS = 100;
/// The pointer rests on another row this long before an open submenu closes.
const LEAVE_MS = 300;

pub const Kind = union(enum) { action, separator, checked: bool, radio: bool, submenu };
pub const Item = struct {
    label: []const u8 = "",
    /// A shortcut hint drawn at the right edge of the row.
    shortcut: []const u8 = "",
    tag: []const u8 = "",
    kind: Kind = .action,
    disabled: bool = false,
    /// Null: root. A non-null parent must precede this item and be a submenu.
    parent: ?u8 = null,
    /// A tooltip beside the row on hover, also on a disabled row (its reason).
    tip: []const u8 = "",
    /// The glyph in the mark column of an action row.
    icon: command.Icon = .none,
};

pub const CloseCause = enum { escape, outside_press, picked, programmatic, focus_lost, tab };
pub const Result = struct {
    opened: bool = false,
    closed: ?CloseCause = null,
    /// The original index of the picked item, also for nested items.
    picked: ?u32 = null,
    /// Only `dropdown` can fire its primary button independently of the menu.
    fired: bool = false,
};

pub const Options = struct {
    key: id_file.Key = .none,
    tag: []const u8 = "",
    disabled: bool = false,
    tab_index: u16 = 0,
    side: Popover.Side = .below,
    align_to: Popover.Align = .start,
    /// Null sizes the menu to its widest row, within the frame.
    width: ?f32 = null,
    /// For a menu opened by a pointer, the point to use instead of the anchor box.
    origin: ?metrics.Point = null,
};

pub const DropdownOptions = struct {
    button: Button.Options = .{},
    trigger_tag: []const u8 = "",
};

options: Options = .{},

pub fn new() Menu {
    return .{};
}

pub fn key(menu: Menu, value: id_file.Key) Menu {
    var next = menu;
    next.options.key = value;
    return next;
}

pub fn tag(menu: Menu, value: []const u8) Menu {
    var next = menu;
    next.options.tag = value;
    return next;
}

pub fn disabled(menu: Menu, value: bool) Menu {
    var next = menu;
    next.options.disabled = value;
    return next;
}

pub fn tab_index(menu: Menu, value: u16) Menu {
    var next = menu;
    next.options.tab_index = value;
    return next;
}

pub fn side(menu: Menu, value: Popover.Side) Menu {
    var next = menu;
    next.options.side = value;
    return next;
}

pub fn align_to(menu: Menu, value: Popover.Align) Menu {
    var next = menu;
    next.options.align_to = value;
    return next;
}

/// In frame units. Null: the widest row.
pub fn width(menu: Menu, value: ?f32) Menu {
    var next = menu;
    next.options.width = value;
    return next;
}

/// The point where a pointer opened the menu; null uses the anchor box.
pub fn origin(menu: Menu, value: ?metrics.Point) Menu {
    var next = menu;
    next.options.origin = value;
    return next;
}

const Pane = struct { parent: ?u8 = null, active: ?u8 = null };
comptime {
    assert(ITEMS_MAX == 1 + @as(u32, std.math.maxInt(u8)));
}
const State = struct {
    count: u8 = 0,
    panes: [PANE_COUNT_MAX]Pane = @splat(.{}),
    opener: Id = .none,
    origin: ?metrics.Point = null,
    /// A pointer opened the menu: no row is lit until a key moves.
    pointer_open: bool = false,
    query: [QUERY_BYTES_MAX]u8 = undefined,
    query_len: u8 = 0,
    query_deadline_ms: u64 = 0,

    fn top(state: *State) *Pane {
        assert(state.count > 0 and state.count <= PANE_COUNT_MAX);
        return &state.panes[state.count - 1];
    }
};

/// The card of each open pane, for the pointer tests of the next frame. A state slot of its
/// own: `State` fills the 64 bytes of a slot.
const Cards = [PANE_COUNT_MAX]Id;

fn cards_of(ctx: *Context, owner: Id) Error!*Cards {
    return ctx.state(Cards, id_file.make(owner, @src(), .none), 0, @splat(.none));
}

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

/// A menu anchored to the box `anchor`. Call it every frame, also when closed, to get the
/// close and to return the focus.
pub fn show(
    menu: Menu,
    ctx: *Context,
    src: SourceLocation,
    anchor: Id,
    open: *bool,
    items: []const Item,
) Error!Result {
    const id = try ctx.make_id(src, menu.options.key);
    const state = try ctx.state(State, id, 0, .{});
    if (open.* and state.count == 0) state.origin = menu.options.origin;
    const opener = if (ctx.focus == .none) anchor else ctx.focus;
    const owner: Owner = .{ .id = id, .anchor = anchor, .opener = opener };
    return draw(ctx, src, owner, open, items, menu.options, state);
}

/// The entry of `ContextMenu`. A right press on `target` opens the menu at the press with no
/// row lit; Shift+F10 on the focused target opens it at the target's center with the first
/// row lit. A non-null `at` opens the menu at that point when the caller sets `open`.
pub fn show_context(
    menu: Menu,
    ctx: *Context,
    src: SourceLocation,
    target: Id,
    open: *bool,
    items: []const Item,
    at: ?metrics.Point,
) Error!Result {
    const id = try ctx.make_id(src, menu.options.key);
    const state = try ctx.state(State, id, 0, .{});
    if (!menu.options.disabled) {
        if (context_press(ctx, src, target)) |press| {
            state.origin = press.point;
            state.pointer_open = press.pointer;
            state.count = 0;
            open.* = true;
        }
    }
    // A menu still open from an earlier target keeps the control that had the focus first.
    const opener = if (target != .none)
        target
    else if (state.count > 0) state.opener else ctx.focus;
    if (at) |point| {
        // A caller that opens the menu again at another point starts a new menu there.
        const moved = if (state.origin) |last| last.x != point.x or last.y != point.y else true;
        if (open.* and (state.count == 0 or moved)) {
            state.origin = point;
            state.pointer_open = true;
            state.count = 0;
        }
    }
    const owner: Owner = .{ .id = id, .anchor = target, .opener = opener };
    return draw(ctx, src, owner, open, items, menu.options, state);
}

/// A primary button that fires `fired`, and an adjacent caret that opens and anchors the menu.
pub fn dropdown(
    menu: Menu,
    ctx: *Context,
    src: SourceLocation,
    label: []const u8,
    open: *bool,
    items: []const Item,
    options: DropdownOptions,
) Error!Result {
    const anchor = try element_file.box_begin(ctx, src, .{ .key = menu.options.key, .gap = .xs });
    defer element_file.box_end(ctx);
    var primary = options.button;
    primary.disabled = primary.disabled or menu.options.disabled;
    const fired = try Button.draw(ctx, @src(), label, primary);
    const trigger = try IconButton.button(ctx, @src(), .chevron_down, .{
        .accessible_label = "Open menu",
        .tag = options.trigger_tag,
        .disabled = primary.disabled or primary.loading,
        .variant = primary.variant orelse .secondary,
        .size = primary.size orelse .default,
        .tab_index = menu.options.tab_index,
    });
    if (trigger) open.* = !open.*;
    const popup = menu.disabled(primary.disabled or primary.loading);
    var result = try popup.show(ctx, @src(), anchor, open, items);
    result.fired = fired;
    return result;
}

/// The menu as a view element named `name`, anchored to `trigger_el`. A pick queues the
/// `on_pick` listener with `.picked`; a close queues `on_close`.
pub fn element(
    menu: Menu,
    name: []const u8,
    open: *bool,
    trigger_el: elements.Element,
    items: []const Item,
) elements.Element {
    const window = elements.active_window();
    const open_ref = window.add_ref(open) orelse return .none;
    const index = window.alloc_slot(Slot, .{
        .open_ref = open_ref,
        .trigger = trigger_el,
        .items = items,
        .menu = menu,
    }) orelse return .none;
    return elements.widget(.{ .lower = lower, .data = index }).id(name);
}

const Slot = struct {
    open_ref: elements.ViewIndex,
    trigger: elements.Element,
    items: []const Item,
    menu: Menu,
};

fn lower(ctx: *Context, window: *elements.Window, id: Id, node: elements.Element) Error!void {
    const meta = window.meta_of(node);
    const data = window.get_slot(Slot, window.widget_of(node).data);
    const open = window.ref_of(bool, data.open_ref);
    const anchor = if (data.trigger != .none) try window.lower(data.trigger) else id;
    var menu = data.menu.key(.{ .number = @backingInt(id) });
    if (meta.tag.len > 0) menu = menu.tag(meta.tag);
    menu = menu.disabled(menu.options.disabled or meta.disabled);
    const result = try menu.show(ctx, @src(), anchor, open, data.items);
    if (result.picked) |picked| {
        if (meta.pick != .none) try window.queue(meta.pick, .{ .picked = picked });
    }
    if (result.closed != null and meta.close != .none) {
        try window.queue(meta.close, .{ .closed = null });
    }
}

const Press = struct { point: metrics.Point, pointer: bool };

fn context_press(ctx: *Context, src: SourceLocation, id: Id) ?Press {
    const target = ctx.target_of(id) orelse return null;
    const events = ctx.frame_events();
    assert(events.len <= ctx.options.events_max);
    for (events) |*event| {
        if (ctx.match(event, target, src) != .yes) continue;
        const press: Press = switch (event.data) {
            .mouse => |mouse| if (mouse.button == .right and mouse.action == .press)
                .{ .point = mouse.position, .pointer = true }
            else
                continue,
            .key => |key_event| if (key_event.code == .f10 and
                key_event.mods.eql(.{ .shift = true }))
                .{ .point = target.box.center(), .pointer = false }
            else
                continue,
            else => continue,
        };
        ctx.handle(event, src);
        return press;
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
    options: Options,
    state: *State,
) Error!Result {
    if (!open.* or options.disabled) return close(ctx, src, state, .programmatic, null);
    const anchor = if (state.origin) |point|
        metrics.Rect{ .x = point.x, .y = point.y }
    else
        ctx.box_of(owner.anchor) orelse {
            ctx.refresh(src);
            return .{};
        };
    validate(items);
    const opened = state.count == 0;
    if (opened) {
        state.opener = owner.opener;
        state.count = 1;
        state.panes[0] = .{
            .active = if (state.pointer_open) null else step(items, null, null, .home),
        };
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
        // A null row stays null: a pointer open lights no row until a key moves.
        const active = pane.active orelse continue;
        if (selectable(items, active) and items[active].parent == pane.parent) continue;
        pane.active = step(items, pane.parent, null, .home);
    }
    if (!opened) {
        const cards = try cards_of(ctx, owner.id);
        if (input(ctx, src, owner.id, state, cards, anchor, items)) |result| {
            open.* = false;
            return result;
        }
    }
    const frame = ctx.metrics.size;
    const row_height = ctx.metrics.control_height(.default);
    const padding: f32 = @floatFromInt(element_file.box_padding(&ctx.metrics, CARD_INSET, .thin));
    if (frame.width <= 0 or frame.height < row_height + 2 * padding) return .{ .opened = opened };
    const style: PaneStyle = .{
        .options = options,
        .layer = Popover.popup_layer(ctx),
        .row_height = row_height,
        .padding = padding,
        .force_reveal = moved_key(ctx),
    };
    var next_anchor = anchor;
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
    if (state.count == 0) {
        state.pointer_open = false;
        return .{};
    }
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
    cards: *const Cards,
    anchor: metrics.Rect,
    items: []const Item,
) ?Result {
    const events = ctx.frame_events();
    assert(events.len <= ctx.options.events_max);
    for (events) |*event| {
        switch (event.data) {
            .mouse => |mouse| {
                if (mouse.action != .press) continue;
                if (state.origin == null and anchor.contains(mouse.position)) continue;
                if (pane_at(ctx, cards, state.count, mouse.position) != null) continue;
                // The menu draws after the elements under it: one of them may have taken the
                // press already. The press closes the menu all the same; a press that no
                // element took yet is dropped, as for a `dismiss_outside` card.
                if (!event.handled) ctx.drop_presses(src);
                return close(ctx, src, state, .outside_press, null);
            },
            else => if (event.handled) continue,
        }
        switch (event.data) {
            .mouse => unreachable,
            .focus_lost => return close(ctx, src, state, .focus_lost, null),
            .key => |key_event| {
                const mods = key_event.mods;
                if (ctx.focus != id or mods.ctrl or mods.alt or mods.super) continue;
                if (key_event.code == .tab) return close(ctx, src, state, .tab, null);
                const pane = state.top();

                switch (key_event.code) {
                    .up, .down, .home, .end => {
                        pane.active = step(items, pane.parent, pane.active, key_event.code);
                        state.query_len = 0;
                    },
                    .right => if (pane.active) |index| open_child(state, items, index),
                    .left, .escape => {
                        if (state.count > 1) {
                            state.count -= 1;
                            state.query_len = 0;
                        } else if (key_event.code == .escape) {
                            ctx.handle(event, src);
                            return close(ctx, src, state, .escape, null);
                        }
                    },
                    .enter, .codepoint => {
                        if (key_event.code == .enter or key_event.codepoint == ' ') {
                            if (pane.active) |index| {
                                if (items[index].kind == .submenu) {
                                    open_child(state, items, index);
                                } else {
                                    ctx.handle(event, src);
                                    return close(ctx, src, state, .picked, index);
                                }
                            }
                        } else if (key_event.codepoint >= '!' and key_event.codepoint < 0x7f) {
                            type_ahead(state, items, @intCast(key_event.codepoint), ctx.now_ms);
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
    direction: event_file.KeyCode,
) ?u8 {
    assert(items.len <= ITEMS_MAX);
    const count: u32 = @intCast(items.len);
    if (count == 0) return null;
    const backwards = direction == .up or direction == .end;
    const start: u32 = switch (direction) {
        .home => count - 1,
        .end => 0,
        .up => from orelse 0,
        .down => from orelse (count - 1),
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
    const folded = std.ascii.toLower(letter);
    state.query[state.query_len] = folded;
    state.query_len += 1;
    state.query_deadline_ms = now_ms +| TYPE_TIMEOUT_MS;
    if (prefix(items, pane.*, state.query[0..state.query_len])) |index| {
        pane.active = index;
    } else {
        // A repeated letter that is not a longer match cycles through the matching rows.
        state.query[0] = folded;
        state.query_len = 1;
        pane.active = prefix(items, pane.*, state.query[0..1]) orelse pane.active;
    }
}

fn prefix(items: []const Item, pane: Pane, query: []const u8) ?u8 {
    assert(items.len <= ITEMS_MAX and query.len <= QUERY_BYTES_MAX);
    const count: u32 = @intCast(items.len);
    const start: u32 = pane.active orelse (count -| 1);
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
/// The row under the pointer that waits to become the open one.
const Intent = struct {
    level: u8 = 0,
    index: u8 = 0,
    /// The pointer lit the active row, so it draws as hovered, not as picked by the keys.
    by_pointer: bool = false,
    /// 0: nothing waits.
    deadline_ms: u64 = 0,
};

fn intent_of(ctx: *Context, owner: Id) Error!*Intent {
    return ctx.state(Intent, id_file.make(owner, @src(), .none), 0, .{});
}

/// Lights the row under a pointer that moves and opens its submenu after `OPEN_MS`. While a
/// submenu is open, the row beside it must keep the pointer for `LEAVE_MS`: the straight way
/// from a row to its submenu crosses the rows between them.
fn follow_pointer(
    ctx: *Context,
    src: SourceLocation,
    state: *State,
    intent: *Intent,
    items: []const Item,
    level: usize,
    index: u8,
) void {
    const pane = &state.panes[level];
    const child_open = level + 1 < state.count;
    if (child_open and state.panes[level + 1].parent == index) {
        intent.deadline_ms = 0;
        return;
    }
    const waits = intent.deadline_ms != 0 and intent.level == level and intent.index == index;
    if (!waits) {
        if (!pointer_moved(ctx)) return;
        if (!child_open and pane.active != index) {
            pane.active = index;
            intent.by_pointer = true;
            state.query_len = 0;
            ctx.refresh(src);
        }
        if (!child_open and items[index].kind != .submenu) {
            intent.deadline_ms = 0;
            return;
        }
        intent.level = @intCast(level);
        intent.index = index;
        intent.deadline_ms = ctx.now_ms +| @as(u64, if (child_open) LEAVE_MS else OPEN_MS);
    }
    if (ctx.now_ms < intent.deadline_ms) {
        ctx.wake_at(intent.deadline_ms, src);
        return;
    }
    intent.deadline_ms = 0;
    state.count = @intCast(level + 1);
    pane.active = index;
    open_child(state, items, index);
    // A pointer open lights no row of the child.
    if (state.count > level + 1) state.top().active = null;
    ctx.refresh(src);
}

fn pointer_moved(ctx: *Context) bool {
    for (ctx.frame_events()) |event| {
        if (event.data == .motion) return true;
    }
    return false;
}

fn pane_key(id: Id, level: usize) u64 {
    assert(level < PANE_COUNT_MAX);
    return @backingInt(id_file.make(id, @src(), .{ .number = level }));
}

fn pane_at(ctx: *const Context, cards: *const Cards, count: u8, point: metrics.Point) ?usize {
    assert(count <= PANE_COUNT_MAX);
    for (0..count) |offset| {
        const level = count - 1 - offset;
        const box = ctx.box_of(cards[level]) orelse continue;
        if (box.contains(point)) return level;
    }
    return null;
}

const PaneStyle = struct {
    options: Options,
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
    const card_width = style.options.width orelse
        natural_width(ctx, items, rows.list(), style.padding);
    assert(std.math.isFinite(card_width) and card_width > 0);
    const row_gap = ctx.metrics.gap(ROW_GAP);
    const pitch = style.row_height + row_gap;
    const available = @floor((frame.height - 2 * style.padding + row_gap) / pitch);
    const row_limit: u16 = @intFromFloat(@min(available, ITEMS_MAX));
    const visible: u16 = @intCast(@min(row_limit, @max(1, rows.len)));
    const gaps: f32 = @floatFromInt(visible -| 1);
    const size: metrics.Size = .{
        .width = @min(frame.width, card_width),
        .height = style.row_height * @as(f32, @floatFromInt(visible)) +
            gaps * row_gap + 2 * style.padding,
    };
    const pane_side: Popover.Side = if (level == 0) style.options.side else .right;
    const pane_align: Popover.Align = if (level == 0) style.options.align_to else .start;
    const corner = Popover.position_aligned(frame, anchor, size, pane_side, pane_align);
    const cards = try cards_of(ctx, owner);
    // An open menu follows each move: its submenus open and close by the place of the pointer.
    const pointer_level = pane_at(ctx, cards, state.count, ctx.pointer_any());
    var outer = elements.open(ctx);
    var card_el = elements.div()
        .key(pane_key(owner, level))
        .anchored()
        .left(corner.x)
        .top(corner.y)
        .layer(style.layer)
        .popup_shadow()
        .semantic(.menu)
        .flex_col()
        .w(.{ .fixed = size.width })
        .h(.{ .fixed = size.height })
        .p(CARD_INSET)
        .bg(.raised)
        .border_1()
        .rounded(.card)
        .overflow_hidden();
    if (level == 0 and style.options.tag.len > 0) card_el = card_el.tag(style.options.tag);
    const card_tree = try outer.begin_free(ctx, card_el);
    defer card_tree.end(ctx);
    const card = card_tree.id;
    cards[level] = card;
    if (style.layer == .menu) ctx.menu_open_now = true;
    if (pointer_level == level) {
        if (ctx.target_of(card)) |target| {
            if (ctx.take_focus(target)) ctx.focus = owner;
        }
    }
    const intent = try intent_of(ctx, owner);
    // A key took over, or the pointer reached the child pane: the wait is over.
    if (style.force_reveal) intent.* = .{};
    if (pointer_level == level and intent.level < level) intent.deadline_ms = 0;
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
        const drawn = try draw_row(
            ctx,
            src,
            items[index],
            index,
            if (intent.by_pointer and level + 1 == state.count) null else pane.active,
            style.row_height,
            can_click,
        );
        if (drawn.hovered) follow_pointer(ctx, src, state, intent, items, level, index);
        if (drawn.picked) {
            if (items[index].kind != .submenu) return .{ .picked = index };
            intent.* = .{};
            state.count = @intCast(level + 1);
            pane.active = index;
            open_child(state, items, index);
            ctx.refresh(src);
        }
        if (level + 1 < state.count and state.panes[level + 1].parent == index) {
            const offset: f32 = @floatFromInt(row - window.first);
            result.child_anchor = .{
                .x = corner.x,
                .y = corner.y + style.padding + offset * pitch,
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
    var widest = if (ctx.metrics.unit == .pixel) 6 * ctx.metrics.line else 12;
    const padding: f32 = @floatFromInt(ctx.metrics.space(.sm));
    const marks = 2 * mark_width(ctx) + 4 * padding;
    for (indices) |index| {
        const item = items[index];
        if (item.kind == .separator) continue;
        const label = ctx.text_size(.ui, item.label).width;
        const shortcut = ctx.text_size(.mono, item.shortcut).width;
        widest = @max(widest, label + shortcut + marks + 2 * inset);
    }
    return widest;
}

fn mark_width(ctx: *const Context) f32 {
    return if (ctx.metrics.unit == .pixel) ctx.metrics.line else 1;
}

const RowResult = struct { picked: bool = false, hovered: bool = false };
fn draw_row(
    ctx: *Context,
    src: SourceLocation,
    item: Item,
    index: u8,
    active: ?u8,
    height: f32,
    can_click: bool,
) Error!RowResult {
    const marker: command.Icon = switch (item.kind) {
        .checked => |enabled| if (enabled) .check else .none,
        .radio => |enabled| if (enabled) .circle_check else .none,
        .action => item.icon,
        else => .none,
    };
    const id = try ctx.make_id(@src(), .{ .number = index });
    if (item.kind == .separator) {
        try element_file.box_open(ctx, id, .{
            .tag = item.tag,
            .width = .grow,
            .height = .{ .fixed = height },
            .align_y = .center,
        });
        defer ctx.close();
        try component.divider(ctx, @src(), .{});
        return .{};
    }
    var hovered = false;
    var picked = false;
    if (can_click and !item.disabled) {
        if (ctx.target_of(id)) |target| {
            hovered = ctx.hovered(target);
            picked = element_file.clicked(ctx, src, target);
        }
    }
    const look = element_file.resolve(ctx, .menu_item, .xs, .{
        .hover = hovered,
        .on = index == active,
        .disabled = item.disabled,
    });
    {
        try element_file.styled_open(ctx, id, look, .{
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
        _ = try element_file.label(ctx, @src(), item.label, .{
            .color = look.text(),
            .wrap = .none,
        });
        try component.spacer(ctx, @src(), .none);
        if (item.shortcut.len != 0) {
            try KeyHint.put(ctx, @src(), item.shortcut, .{ .disabled = item.disabled });
        }
        if (item.kind == .submenu) try draw_mark(ctx, @src(), .chevron_right, look.text());
    }
    if (item.tip.len != 0) try Tooltip.new(id).text(item.tip).side(.beside).show(ctx);
    return .{ .picked = picked, .hovered = hovered };
}

fn draw_mark(
    ctx: *Context,
    src: SourceLocation,
    icon: command.Icon,
    ink: command.ColorToken,
) Error!void {
    _ = try element_file.box_begin(ctx, src, .{ .width = .{ .fixed = mark_width(ctx) } });
    defer element_file.box_end(ctx);
    if (icon != .none) _ = try element_file.label(ctx, @src(), icon.glyph(), .{
        .color = ink,
        .icon = icon,
        .icon_size = .small,
        .wrap = .none,
    });
}
