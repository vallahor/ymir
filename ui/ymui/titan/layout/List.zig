//! A virtual list with caller-owned selection and caller-drawn row contents.
//! Element forms: `List.new(name)` (a column of `ListItem`s) and `List.virtual(...)` (a scrolled
//! window of rows). Begin/end form: `List.begin`, `row_begin`/`row_end` per row, `List.end`.
const std = @import("std");
const context = @import("ymui").context;
const element = @import("ymui").element;
const elements = @import("ymui").elements;
const command = @import("ymui").command;
const event = @import("ymui").event;
const id_file = @import("ymui").id;
const metrics = @import("ymui").metrics;
const scroll = @import("ymui").scroll;
const measured = @import("ymui").measured_list;

const Context = context.Context;
const Element = elements.Element;
const SourceLocation = std.lang.SourceLocation;
const Id = id_file.Id;
const assert = std.debug.assert;

pub const ROWS_MAX = 16_384;
pub const WINDOW_ROWS_MAX = 128;
pub const ROW_ACTIONS_MAX = 4;
pub const DEFAULT_OVERSCAN: u32 = 2;
const PREFIX_BYTES_MAX = 32;
const TYPE_AHEAD_MS = 700;
pub const Cache = measured.LayoutCache(3 * WINDOW_ROWS_MAX);
pub const Error = context.Error || measured.Error;

pub const Action = struct {
    label: []const u8,
    tag: []const u8 = "",
    icon: command.Icon = .none,
    disabled: bool = false,
};

pub const Row = struct {
    /// Accessible name and type-ahead text. The caller still draws the contents.
    label: []const u8 = "",
    tag: []const u8 = "",
    disabled: bool = false,
    kind: enum { item, section } = .item,
    actions: []const Action = &.{},

    fn selectable(row: Row) bool {
        return row.kind == .item and !row.disabled;
    }
};

pub const Mode = enum { single, multiple };

/// Positions refer to the caller's current order. Reset or remap them when that order changes.
pub const Selection = struct {
    const Set = std.bit_set.Static(ROWS_MAX);
    cursor: ?u32 = null,
    anchor: ?u32 = null,
    selected: Set = .empty,

    pub fn contains(selection: *const Selection, index: u32) bool {
        return selection.selected.isSet(index);
    }

    pub fn select_only(selection: *Selection, index: u32) void {
        selection.* = .{ .cursor = index, .anchor = index };
        selection.selected.set(index);
    }

    /// Shift selects the enabled range from the anchor. Ctrl/Super toggles a row, or adds
    /// the range when held with Shift. A plain action replaces the selection.
    pub fn pick(
        selection: *Selection,
        rows: []const Row,
        index: u32,
        mode: Mode,
        mods: event.Modifiers,
    ) bool {
        assert(rows.len <= ROWS_MAX);
        assert(index < rows.len);
        if (!rows[index].selectable()) return false;
        const before = selection.selected;
        const anchor = selection.anchor orelse selection.cursor orelse index;
        selection.cursor = index;
        const command_key = mods.ctrl or mods.super;
        if (mode == .multiple and mods.shift) {
            const start = @min(index, anchor);
            const stop = @min(@max(index, anchor) +| 1, rows.len);
            if (!command_key) selection.selected = .empty;
            for (start..stop) |at| {
                if (rows[at].selectable()) selection.selected.set(at);
            }
            selection.anchor = @min(anchor, @as(u32, @intCast(rows.len - 1)));
        } else if (mode == .multiple and command_key) {
            selection.anchor = index;
            selection.selected.toggle(index);
        } else selection.select_only(index);
        return !before.eql(selection.selected);
    }
};

pub const Measurement = struct {
    /// One cache per list. The list ages it after measuring the window.
    cache: *Cache,
    model: *measured.Model,
    width: f32,
    /// Body height, excluding the sticky slot.
    height: f32,

    fn row_height(source: Measurement, row: u32) measured.Error!f32 {
        const key = source.model.key(source.model, row);
        if (source.cache.cached(key, source.width)) |height| return height;
        const height = source.model.measure(source.model, row, source.width);
        try source.cache.store(key, source.width, height);
        return height;
    }

    fn first_before(source: Measurement, last: u32) measured.Error!u32 {
        var first = last;
        var left: f64 = source.height - try source.row_height(last);
        for (0..WINDOW_ROWS_MAX - 1) |_| {
            if (first == 0 or left <= 0) break;
            left -= try source.row_height(first - 1);
            if (left < 0) break;
            first -= 1;
        }
        return first;
    }
};

pub const Options = struct {
    key: id_file.Key = .none,
    tag: []const u8 = "",
    disabled: bool = false,
    tab_index: u16 = 0,
    width: element.Sizing = .grow,
    /// Body slots for fixed rows, or the fallback Page key step for a measured list.
    rows: u16 = 6,
    row_height: ?f32 = null,
    measurement: ?Measurement = null,
    mode: Mode = .single,
    /// Reserve a slot above the body for the most recent section. Later headings stay in flow.
    sticky_headers: bool = false,
    /// When set, read navigation from this focus owner instead of registering a tab stop.
    keyboard_owner: ?Id = null,
    type_ahead: bool = true,
    row_semantic: command.Semantic = .list_item,
    gap: metrics.Space = .menu_row_gap,
    force_reveal: bool = false,
};

pub const Result = struct { changed: bool = false, activated: ?u32 = null };

pub const Window = struct {
    id: Id,
    first: u32,
    end: u32,
    result: Result,
    sideways: f32,
    heights: [WINDOW_ROWS_MAX]f32 = undefined,
    fixed_height: f32,
    measured_rows: bool,
    ring: bool,

    pub fn row_height(window: *const Window, index: u32) f32 {
        assert(index >= window.first);
        assert(index < window.end);
        if (window.measured_rows) return window.heights[index - window.first];
        return window.fixed_height;
    }
};

const State = struct {
    first: u32 = 0,
    page: u16 = 0,
    prefix: [PREFIX_BYTES_MAX]u8 = undefined,
    prefix_len: u8 = 0,
    typed_ms: u64 = 0,
};

/// Draw each row in `[first, end)` using `row_begin` / `row_end`, then call `end`.
pub fn begin(
    ctx: *Context,
    src: SourceLocation,
    rows: []const Row,
    selection: *Selection,
    options: Options,
) Error!Window {
    assert(rows.len <= ROWS_MAX);
    assert(options.rows > 0);
    assert(options.rows <= WINDOW_ROWS_MAX);
    const height = options.row_height orelse ctx.metrics.control_height(.medium);
    assert(std.math.isFinite(height));
    assert(height > 0);
    const count: u32 = @intCast(rows.len);
    const id = try ctx.make_id(src, options.key);
    const state = try ctx.state(State, id, 0, .{});
    const hit = try element.interact(ctx, src, id, .{
        .tab = if (options.keyboard_owner == null) .field else null,
        .tab_index = options.tab_index,
        .disabled = options.disabled or options.keyboard_owner != null,
        .click = false,
    });
    const owner = options.keyboard_owner orelse id;
    const page = if (state.page > 0) state.page else options.rows;
    const result = if (!options.disabled and ctx.focus == owner)
        read_keys(ctx, src, rows, selection, state, options, page)
    else
        Result{};
    const reveal = valid_cursor(rows, selection.cursor);
    const source = options.measurement;
    defer if (source) |value| value.cache.end_frame();
    const bounds = if (source) |value| try measured_bounds(value, count, reveal) else null;
    const slots: f32 = @floatFromInt(options.rows);
    const gap_space: metrics.Space = if (source != null) .none else options.gap;
    const gap = ctx.metrics.gap(gap_space);
    const body = if (source) |value| value.height else height * slots;
    const sticky_extra: f32 = if (options.sticky_headers) height + gap else 0;
    const total = body + sticky_extra;
    const width: element.Sizing = if (source) |value| .{ .fixed = value.width } else options.width;
    try element.box_open(ctx, id, .{ .tag = options.tag, .width = width, .direction = .column });
    errdefer ctx.close();
    const scroll_src = @src();
    const scrolled = if (options.disabled) frozen: {
        const scroll_id = try ctx.make_id(scroll_src, .none);
        const limit = if (bounds) |b| b.last_first else count -| options.rows;
        const first = @min(state.first, limit);
        const gaps: f32 = @floatFromInt(options.rows -| 1);
        try element.box_open(ctx, scroll_id, .{
            .direction = .column,
            .width = width,
            .height = .{ .fixed = total + gaps * gap },
            .gap = gap_space,
            .clip_x = true,
            .clip_y = true,
        });
        break :frozen scroll.Window{
            .id = scroll_id,
            .first = first,
            .end = @min(count, first + options.rows),
        };
    } else try scroll.scroll_list_begin(ctx, scroll_src, count, .{
        .rows = options.rows,
        .row_height = total / slots,
        .width = width,
        .gap = gap_space,
        .reveal = reveal,
        .force_reveal = options.force_reveal or result.changed,
        .measured = if (bounds) |b| .{
            .last_first = b.last_first,
            .reveal_first = b.reveal_first,
        } else null,
    });
    errdefer scroll.scroll_list_end(ctx);
    state.first = scrolled.first;
    var window: Window = .{
        .id = id,
        .first = scrolled.first,
        .end = scrolled.end,
        .result = result,
        .sideways = scrolled.sideways,
        .fixed_height = height,
        .measured_rows = source != null,
        .ring = hit.ring,
    };
    if (options.sticky_headers) {
        try sticky_header(ctx, rows, window.first, height);
        if (window.first < count and rows[window.first].kind == .section) {
            window.first += 1;
            window.end = @min(count, window.end + 1);
        }
    }
    if (source) |value| {
        const visible = try value.cache.visible(.{
            .first = window.first,
            .count = count,
            .width = value.width,
            .height = body,
        }, &window.heights, value.model);
        window.end = visible.end;
    }
    state.page = @intCast(window.end - window.first);
    return window;
}

const Bounds = struct { last_first: u32 = 0, reveal_first: u32 = 0 };

fn measured_bounds(source: Measurement, count: u32, reveal: ?u32) measured.Error!Bounds {
    if (!std.math.isFinite(source.width) or source.width < 0) return error.InvalidWidth;
    if (!std.math.isFinite(source.height) or source.height <= 0) return error.InvalidHeight;
    return .{
        .last_first = if (count > 0) try source.first_before(count - 1) else 0,
        .reveal_first = if (reveal) |index| try source.first_before(index) else 0,
    };
}

fn sticky_header(ctx: *Context, rows: []const Row, first: u32, height: f32) context.Error!void {
    assert(rows.len <= ROWS_MAX);
    const stop = @min(rows.len, @as(usize, first) + 1);
    const heading = for (0..stop) |offset| {
        const index = stop - 1 - offset;
        if (rows[index].kind == .section) break rows[index];
    } else null;
    const id = try ctx.make_id(@src(), .none);
    try section_open(ctx, id, heading orelse .{}, height);
    ctx.close();
}

fn section_open(ctx: *Context, id: Id, row: Row, height: f32) context.Error!void {
    const look = element.resolve(ctx, .table_header, .sm, .{});
    try element.styled_open(ctx, id, look, .{
        .tag = row.tag,
        .semantic = if (row.kind == .section) .heading else .none,
        .width = .grow,
        .height = .{ .fixed = height },
        .padding_x = .sm,
        .align_y = .center,
        .reserve_border = false,
        .clip_x = true,
    });
    errdefer ctx.close();
    if (row.kind == .section) {
        _ = try element.label(ctx, @src(), row.label, .{
            .role = .small,
            .color = look.look.text,
            .wrap = .none,
        });
    }
}

pub fn end(ctx: *Context) void {
    scroll.scroll_list_end(ctx);
    ctx.close();
}

pub const RowSlot = struct {
    color: command.ColorToken = .text,
    click: ?event.Mouse = null,
    changed: bool = false,
    /// The position in this row's actions. A pick does not select or activate the row.
    action: ?u8 = null,
    actions_disabled: bool = false,
};

/// Opens a row. Leave section slots empty. If the row has actions, put its content in a
/// growing, clipped box and call `row_actions` before `row_end` to draw the trailing controls.
pub fn row_begin(
    ctx: *Context,
    window: *const Window,
    rows: []const Row,
    index: u32,
    selection: *Selection,
    options: Options,
) context.Error!RowSlot {
    const row = rows[index];
    assert(row.actions.len <= ROW_ACTIONS_MAX);
    const id = try ctx.make_id(@src(), .{ .number = index });
    const height = window.row_height(index);
    if (row.kind == .section) {
        try section_open(ctx, id, row, height);
        return .{};
    }
    const disabled = options.disabled or row.disabled;
    var slot: RowSlot = .{ .actions_disabled = disabled };
    slot.action = read_actions(ctx, id, row.actions, disabled);
    var hover = false;
    if (!disabled) if (ctx.target_of(id)) |target| {
        hover = ctx.hovered(target);
        if (row_click(ctx, target)) |mouse| {
            slot.click = mouse;
            slot.changed = selection.pick(rows, index, options.mode, mouse.mods);
            ctx.refresh(@src());
        }
    };
    if (disabled and ctx.capture == id) ctx.capture_release(id);
    const look = try element.resolve_hover(ctx, @src(), id, .list, .{
        .on = !disabled and selection.contains(index),
        .hover = hover,
        .active = !disabled and ctx.capture == id and ctx.pointer_down,
        .focus = !disabled and window.ring and selection.cursor == index,
        .disabled = disabled,
    });
    try element.styled_open(ctx, id, look, .{
        .tag = row.tag,
        .semantic = options.row_semantic,
        .accessible_label = row.label,
        .width = .grow,
        .height = .{ .fixed = height },
        .align_y = .center,
        .padding_x = .sm,
        .gap = if (row.actions.len > 0) .xs else .none,
        .overlay_border = true,
        .clip_x = true,
    });
    slot.color = look.look.text;
    return slot;
}

fn action_source() SourceLocation {
    return @src();
}

fn read_actions(ctx: *Context, row: Id, actions: []const Action, disabled: bool) ?u8 {
    assert(actions.len <= ROW_ACTIONS_MAX);
    var result: ?u8 = null;
    for (actions, 0..) |action, index| {
        const id = id_file.make(row, action_source(), .{ .number = index });
        if (disabled) {
            ctx.capture_release(id);
            continue;
        }
        const target = ctx.target_of(id) orelse continue;
        // Route child clicks first, including disabled controls, so they never select the row.
        if (row_click(ctx, target) != null) {
            if (!action.disabled) result = @intCast(index);
        }
    }
    return result;
}

/// Draw a row's actions after its content, inside the open row. The list keeps its Tab stop.
pub fn row_actions(ctx: *Context, row: Row, slot: RowSlot) context.Error!void {
    assert(row.actions.len <= ROW_ACTIONS_MAX);
    if (row.kind != .item) return;
    for (row.actions, 0..) |action, index| {
        const id = try ctx.make_id(action_source(), .{ .number = index });
        const target = ctx.target_of(id);
        const disabled = slot.actions_disabled or action.disabled;
        const hovered = if (target) |hit| ctx.hovered(hit) else false;
        const look = try element.resolve_hover(ctx, @src(), id, .subtle, .{
            .hover = hovered and !disabled,
            .disabled = disabled,
            .active = !disabled and ctx.capture == id and ctx.pointer_down,
        });
        try draw_action(ctx, id, action, look);
    }
}

fn draw_action(ctx: *Context, id: Id, action: Action, look: element.Resolved) context.Error!void {
    const icon = action.icon != .none;
    const width: f32 = if (ctx.metrics.unit == .cell) 3 else ctx.metrics.control_height(.compact);
    try element.styled_open(ctx, id, look, .{
        .tag = action.tag,
        .accessible_label = action.label,
        .semantic = .button,
        .width = if (icon) .{ .fixed = width } else .fit,
        .height = .grow,
        .align_x = .center,
        .align_y = .center,
        .padding_x = if (icon) .none else .sm,
        .reserve_border = false,
    });
    defer ctx.close();
    _ = try element.label(ctx, @src(), if (icon) action.icon.glyph() else action.label, .{
        .color = look.text(),
        .icon = action.icon,
        .icon_size = .small,
        .wrap = .none,
    });
}

pub fn row_end(ctx: *Context) void {
    ctx.close();
}

/// Report a left click inside a clipped row target. The caller owns its focus policy.
pub fn row_click(ctx: *Context, target: context.Target) ?event.Mouse {
    const events = ctx.frame_events();
    assert(events.len <= ctx.options.events_max);
    var clicked: ?event.Mouse = null;
    for (events) |*input| {
        const mouse = switch (input.data) {
            .mouse => |mouse| mouse,
            else => continue,
        };
        if (mouse.button != .left) continue;
        if (mouse.action == .release and ctx.capture != target.id) continue;
        if (ctx.match(input, target, @src()) != .yes) continue;
        ctx.handle(input, @src());
        switch (mouse.action) {
            .press => ctx.capture_set(target.id),
            .release => {
                ctx.capture_release(target.id);
                if (ctx.match_point(mouse.position, target) == .yes) clicked = mouse;
            },
        }
    }
    return clicked;
}

fn valid_cursor(rows: []const Row, cursor: ?u32) ?u32 {
    const at = cursor orelse return null;
    if (at >= rows.len or !rows[at].selectable()) return null;
    return at;
}

fn seek(rows: []const Row, start: u32, up: bool) ?u32 {
    assert(rows.len <= ROWS_MAX);
    assert(start < rows.len);
    for (0..if (up) start + 1 else rows.len - start) |step| {
        const delta: u32 = @intCast(step);
        const at = if (up) start - delta else start + delta;
        if (rows[at].selectable()) return at;
    }
    return null;
}

/// Find an enabled row for an arrow, Home, End, or Page key.
pub fn navigation_target(
    rows: []const Row,
    cursor: ?u32,
    code: event.KeyCode,
    page: u16,
) ?u32 {
    assert(rows.len <= ROWS_MAX);
    if (cursor) |at| assert(at < rows.len);
    if (rows.len == 0) return null;
    const last: u32 = @intCast(rows.len - 1);
    return switch (code) {
        .home => seek(rows, 0, false),
        .end => seek(rows, last, true),
        .up => up: {
            const at = cursor orelse break :up seek(rows, last, true);
            break :up if (at > 0) seek(rows, at - 1, true) else null;
        },
        .down => down: {
            const at = cursor orelse break :down seek(rows, 0, false);
            break :down if (at < last) seek(rows, at + 1, false) else null;
        },
        .page_up => seek(rows, (cursor orelse 0) -| page, true) orelse seek(rows, 0, false),
        .page_down => if (cursor) |at| seek(rows, @min(last, at + page), false) orelse
            seek(rows, last, true) else seek(rows, 0, false),
        else => unreachable,
    };
}

fn read_keys(
    ctx: *Context,
    src: SourceLocation,
    rows: []const Row,
    selection: *Selection,
    state: *State,
    options: Options,
    page: u16,
) Result {
    var result: Result = .{};
    const events = ctx.frame_events();
    assert(events.len <= ctx.options.events_max);
    for (events) |*input| {
        if (input.handled) continue;
        const key = switch (input.data) {
            .key => |key| key,
            else => continue,
        };
        if (key.mods.alt) continue;
        const cursor = valid_cursor(rows, selection.cursor);
        const command_key = key.mods.ctrl or key.mods.super;
        switch (key.code) {
            .up, .down, .home, .end, .page_up, .page_down => {
                state.prefix_len = 0;
                if (navigation_target(rows, cursor, key.code, page)) |index| {
                    if (options.mode == .multiple and command_key and !key.mods.shift) {
                        selection.cursor = index;
                    } else {
                        const changed = selection.pick(rows, index, options.mode, key.mods);
                        result.changed = result.changed or changed;
                    }
                }
            },
            .enter => {
                if (!key.mods.is_none()) continue;
                result.activated = cursor;
            },
            .codepoint => {
                if (key.codepoint == ' ' and options.keyboard_owner == null) {
                    if (cursor) |index| {
                        const mods = if (options.mode == .multiple and !key.mods.shift)
                            event.Modifiers{ .ctrl = true }
                        else
                            key.mods;
                        const changed = selection.pick(rows, index, options.mode, mods);
                        result.changed = result.changed or changed;
                    }
                } else {
                    if (!options.type_ahead or command_key or key.text.len == 0) continue;
                    const text = ctx.event_text(key.text);
                    if (text.len > PREFIX_BYTES_MAX or key.codepoint < ' ') continue;
                    if (type_ahead(state, rows, cursor, text, ctx.now_ms)) |index| {
                        const changed = selection.pick(rows, index, options.mode, .{});
                        result.changed = result.changed or changed;
                    }
                }
            },
            else => continue,
        }
        ctx.handle(input, src);
    }
    return result;
}

fn type_ahead(state: *State, rows: []const Row, cursor: ?u32, text: []const u8, now: u64) ?u32 {
    assert(text.len <= PREFIX_BYTES_MAX);
    if (now -| state.typed_ms >= TYPE_AHEAD_MS) state.prefix_len = 0;
    state.typed_ms = now;
    const before = state.prefix_len;
    if (before + @as(usize, text.len) <= PREFIX_BYTES_MAX) {
        @memcpy(state.prefix[before..][0..text.len], text);
        state.prefix_len = before + @as(u8, @intCast(text.len));
        const start = if (before > 0) cursor orelse 0 else if (cursor) |at| at + 1 else 0;
        if (prefix_match(rows, start, state.prefix[0..state.prefix_len])) |at| return at;
    }
    @memcpy(state.prefix[0..text.len], text);
    state.prefix_len = @intCast(text.len);
    return prefix_match(rows, if (cursor) |at| at + 1 else 0, text);
}

fn prefix_match(rows: []const Row, start: u32, prefix: []const u8) ?u32 {
    assert(rows.len <= ROWS_MAX);
    for (0..rows.len) |offset| {
        const at = (start + offset) % rows.len;
        const row = rows[at];
        if (row.selectable() and row.label.len >= prefix.len) {
            if (std.ascii.eqlIgnoreCase(row.label[0..prefix.len], prefix)) return @intCast(at);
        }
    }
    return null;
}

pub const VirtualOptions = struct {
    rows: u16 = 6,
    row_height: ?f32 = null,
    width: element.Sizing = .grow,
    mode: Mode = .single,
    disabled: bool = false,
    tab_index: u16 = 0,
    type_ahead: bool = true,
    row_semantic: command.Semantic = .list_item,
};

const VirtualSlot = struct {
    rows: []const Row,
    selection_ref: elements.ViewIndex,
    ctx_ref: elements.ViewIndex,
    options: VirtualOptions,
};

/// A column of `ListItem`s.
pub fn new(name: []const u8) Element {
    return elements.div().id(name).flex_col().w_full().semantic(.group);
}

/// A scrolled window of `rows`: `row_fn` builds the contents of each visible item row only.
pub fn virtual(
    comptime RowCtx: type,
    name: []const u8,
    rows: []const Row,
    selection: *Selection,
    options: VirtualOptions,
    row_ctx: *RowCtx,
    comptime row_fn: fn (ctx_ptr: *RowCtx, index: u32, slot: RowSlot) Element,
) Element {
    const Lower = struct {
        fn call(ctx: *Context, window: *elements.Window, id: Id, node: Element) context.Error!void {
            const meta = window.meta_of(node);
            const data = window.get_slot(VirtualSlot, window.widget_of(node).data);
            const sel = window.ref_of(Selection, data.selection_ref);
            const user_ctx = window.ref_of(RowCtx, data.ctx_ref);
            const o = data.options;
            const list_opts: Options = .{
                .key = .{ .number = @backingInt(id) },
                .tag = meta.tag,
                .disabled = o.disabled or meta.disabled,
                .tab_index = if (meta.tab_index != 0) meta.tab_index else o.tab_index,
                .width = if (meta.width != .fit) meta.width else o.width,
                .rows = o.rows,
                .row_height = o.row_height,
                .mode = o.mode,
                .type_ahead = o.type_ahead,
                .row_semantic = o.row_semantic,
            };
            const opened = begin(ctx, @src(), data.rows, sel, list_opts);
            const list_win = opened catch |err| switch (err) {
                error.InvalidWidth, error.InvalidHeight, error.CacheFull, error.WindowFull => {
                    return error.CommandsFull;
                },
                else => |ctx_err| return ctx_err,
            };
            defer end(ctx);
            var changed = list_win.result.changed;
            var picked: ?u32 = list_win.result.activated;
            var idx = list_win.first;
            while (idx < list_win.end) : (idx += 1) {
                const row_slot = try row_begin(ctx, &list_win, data.rows, idx, sel, list_opts);
                defer row_end(ctx);
                if (row_slot.changed) changed = true;
                if (row_slot.click != null) picked = idx;
                if (data.rows[idx].kind != .section) {
                    const content = row_fn(user_ctx, idx, row_slot);
                    if (content != .none) _ = try window.lower(content);
                }
            }
            if (changed and meta.change != .none) {
                try window.queue(meta.change, .{ .changed = true });
            }
            if (picked) |row_idx| {
                if (meta.pick != .none) try window.queue(meta.pick, .{ .picked = row_idx });
            }
        }
    };
    const window = elements.active_window();
    const sel_ref = window.add_ref(selection) orelse return .none;
    const ctx_ref = window.add_ref(row_ctx) orelse return .none;
    const index = window.alloc_slot(VirtualSlot, .{
        .rows = rows,
        .selection_ref = sel_ref,
        .ctx_ref = ctx_ref,
        .options = options,
    }) orelse return .none;
    return elements.widget(.{ .lower = Lower.call, .data = index }).id(name);
}
/// Visible slice `[first..end]` of a uniform-height virtual list with top/bottom spacer heights
/// so 100k+ rows enter Levi as `O(visible_rows)` nodes (docs/design/levi.md §5.4).
pub const UniformWindow = struct {
    first: u32 = 0,
    end: u32 = 0,
    top_spacer: f32 = 0,
    bottom_spacer: f32 = 0,
    total_height: f32 = 0,
};

/// Computes the visible row range `[first..end]` plus `overscan` rows on each side directly from
/// `scroll_offset / row_height` and `viewport_height`. Zero allocations.
pub fn visible_range(
    total_rows: u32,
    row_height: f32,
    scroll_offset: f32,
    viewport_height: f32,
    overscan: u32,
) UniformWindow {
    if (total_rows == 0 or row_height <= 0 or viewport_height <= 0) return .{};
    const total_h = @as(f32, @floatFromInt(total_rows)) * row_height;
    const max_offset = @max(@as(f32, 0), total_h - viewport_height);
    const clamped_offset = @max(@as(f32, 0), @min(scroll_offset, max_offset));
    const raw_first: u32 = @intFromFloat(@floor(clamped_offset / row_height));
    const visible_count: u32 = @intFromFloat(@ceil(viewport_height / row_height));
    const first = raw_first -| overscan;
    const end_idx = @min(total_rows, raw_first +| visible_count +| overscan +| 1);
    const top_spacer = @as(f32, @floatFromInt(first)) * row_height;
    const bottom_spacer = @as(f32, @floatFromInt(total_rows - end_idx)) * row_height;
    return .{
        .first = first,
        .end = end_idx,
        .top_spacer = top_spacer,
        .bottom_spacer = bottom_spacer,
        .total_height = total_h,
    };
}

test "titan.layout.List: visible_range virtualizes 100k rows with overscan and spacers" {
    const w = visible_range(100_000, 24.0, 24_000.0, 480.0, DEFAULT_OVERSCAN);
    try std.testing.expectEqual(@as(u32, 998), w.first);
    try std.testing.expectEqual(@as(u32, 1023), w.end);
    try std.testing.expectEqual(@as(f32, 998.0 * 24.0), w.top_spacer);
    try std.testing.expectEqual(@as(f32, (100_000.0 - 1023.0) * 24.0), w.bottom_spacer);
    try std.testing.expectEqual(@as(f32, 100_000.0 * 24.0), w.total_height);
}
