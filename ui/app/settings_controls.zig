//! The controls of a Settings page, built from ymui primitives: the centered page column (it
//! scrolls), a section header, the card row (title, wrapped description, control, reset), a
//! segmented choice and a select field with its list. The names and options follow the
//! settings row of the ymui kit, so a later move to the kit is a rename.

const std = @import("std");
const ymui = @import("ymui");

const Context = ymui.Context;
const Error = ymui.context.Error;
const Id = ymui.Id;
const Key = ymui.id.Key;
const BoxOptions = ymui.element.BoxOptions;
const Source = std.lang.SourceLocation;
const assert = std.debug.assert;

/// The glyph of a row's reset, as the reference draws it.
pub const RESET_ICON: ymui.command.Icon = .rotate_ccw;
pub const RESET_TIP = "Reset to default";
pub const PAGE_WIDTH_MAX: f32 = 720;
/// The width of a select field.
pub const SELECT_WIDTH: f32 = 150;
/// A row's text keeps this much beside its control, else the control goes under the text.
const TEXT_WIDTH_MIN: f32 = 160;
const CONTROL_GAP: f32 = 24;
const STACK_GAP: f32 = 8;
const ROW_HEIGHT_MIN: f32 = 36;
const LINE_HEIGHT_MIN: f32 = 28;
const LIST_ROWS_MAX: u32 = 10;
const WHEEL_LINES: f32 = 3;

/// A length in logical pixels in the frame's unit; `cells`: the length in a cell frame.
fn px(ctx: *const Context, pixels: f32, cells: f32) f32 {
    if (ctx.metrics.unit != .pixel) return cells;
    return @round(pixels * ctx.metrics.line / 20);
}

fn px_u16(ctx: *const Context, pixels: f32, cells: f32) u16 {
    return @intFromFloat(@max(0, @min(65535, px(ctx, pixels, cells))));
}

/// The exact lengths of a box that the space tokens do not hold.
const Exact = struct {
    left: ?u16 = null,
    right: ?u16 = null,
    top: ?u16 = null,
    bottom: ?u16 = null,
    gap: ?u16 = null,
    offset_y: f32 = 0,
};

/// Opens a box as `element.box_open` does, with the exact lengths of `exact`.
fn open_exact(ctx: *Context, id: Id, options: BoxOptions, exact: Exact) Error!void {
    var declaration = ymui.element.box_declaration(ctx, options);
    if (exact.left) |left| declaration.layout.padding.left = left;
    if (exact.right) |right| declaration.layout.padding.right = right;
    if (exact.top) |top| declaration.layout.padding.top = top;
    if (exact.bottom) |bottom| declaration.layout.padding.bottom = bottom;
    if (exact.gap) |gap| declaration.layout.child_gap = gap;
    declaration.clip.child_offset.y = exact.offset_y;
    try ctx.open(id, declaration, .{
        .semantic = options.semantic,
        .label = try ctx.add_text(options.accessible_label),
        .states = options.states,
        .color = options.fill,
        .border_color = options.border_color,
        .border = options.border,
        .radius = options.radius,
        .tag = try ctx.add_tag(id, options.tag),
    });
}

pub const PageOptions = struct {
    key: Key = .none,
    tag: []const u8 = "",
    max_width: f32 = PAGE_WIDTH_MAX,
    /// Scroll so that this element (a row) is in view, from the last layout.
    reveal: ?Id = null,
};

const PageScroll = struct {
    offset: f32 = 0,
    remainder: f32 = 0,
};

fn content_src() Source {
    return @src();
}

/// Opens the page: a column at most `max_width` wide, centered in the space that is left, with
/// the reference margins. The wheel scrolls it. Close it with `page_column_end`.
pub fn page_column_begin(ctx: *Context, src: Source, options: PageOptions) Error!Id {
    const viewport = try ctx.make_id(src, options.key);
    const scroll = try ctx.state(PageScroll, viewport, 0, .{});
    if (ctx.target_of(viewport)) |target| for (ctx.frame_events()) |*event| {
        const wheel = switch (event.data) {
            .wheel => |wheel| wheel,
            else => continue,
        };
        if (event.handled or ctx.match(event, target, @src()) != .yes) continue;
        ctx.handle(event, src);
        const down, _ = ymui.scroll.wheel_axes(wheel);
        const rows = ymui.scroll.wheel_rows(&scroll.remainder, down);
        scroll.offset += @as(f32, @floatFromInt(rows)) * WHEEL_LINES * ctx.metrics.line;
    };
    const content = ymui.id.make(viewport, content_src(), .none);
    const view = ctx.box_of(viewport);
    const view_height = if (view) |box| box.height else ctx.metrics.size.height;
    if (options.reveal) |row_id| {
        if (ctx.box_of(row_id)) |row| if (ctx.box_of(content)) |page| {
            const top = row.y - page.y;
            if (top < scroll.offset) scroll.offset = top;
            if (top + row.height > scroll.offset + view_height)
                scroll.offset = top + row.height - view_height;
        };
    }
    const content_height = if (ctx.box_of(content)) |box| box.height else 0;
    const margin = px_u16(ctx, 24, 1);
    scroll.offset = std.math.clamp(scroll.offset, 0, @max(0, content_height - view_height));
    try open_exact(ctx, viewport, .{
        .tag = options.tag,
        .direction = .column,
        .width = .grow,
        .height = .grow,
        .align_x = .center,
        // No clip on x: Clay would size the grow column to the unwrapped text.
        .clip_y = true,
    }, .{ .left = margin, .right = margin, .offset_y = -scroll.offset });
    // Clay sizes the column in this frame: a width from the last layout would lag a resize.
    const made = try ctx.make_id(content_src(), .none);
    assert(made == content);
    const widest = px(ctx, options.max_width, options.max_width);
    try open_exact(ctx, made, .{
        .direction = .column,
        .width = .grow,
        .width_max = @max(0, widest - 2 * @as(f32, @floatFromInt(margin))),
    }, .{
        .top = px_u16(ctx, 20, 0),
        .bottom = px_u16(ctx, 32, 1),
    });
    return viewport;
}

pub fn page_column_end(ctx: *Context) void {
    ctx.close();
    ctx.close();
}

pub const SectionOptions = struct {
    key: Key = .none,
    tag: []const u8 = "",
};

/// A section title over a hairline, with the reference space above and under it.
pub fn section_header(
    ctx: *Context,
    src: Source,
    title: []const u8,
    options: SectionOptions,
) Error!void {
    _ = try ymui.column_begin(ctx, src, .{
        .key = options.key,
        .tag = options.tag,
        .width = .grow,
    });
    defer ymui.column_end(ctx);
    try ymui.component.section(ctx, @src(), title);
}

pub const RowOptions = struct {
    key: Key = .none,
    tag: []const u8 = "",
    /// Empty: the controls take the whole row.
    title: []const u8,
    description: []const u8 = "",
    /// The value is not the default: the reset icon shows.
    dirty: bool = false,
    /// The width of the control when known before its first layout (stacking).
    control_width: ?f32 = null,
    /// A search jumped to this row: the selection fill shows.
    lit: bool = false,
    /// The test tag of the title.
    title_tag: []const u8 = "",
};

pub const Row = struct {
    id: Id,
    /// The reset icon fired in this frame.
    reset: bool,
    /// The control is under the text: it was too wide to leave the text its room.
    stacked: bool,
};

fn control_src() Source {
    return @src();
}

/// Opens a row: the title (with the reset icon when dirty) and the wrapped description at the
/// left, then the controls that the caller declares, until `settings_row_end`. A hairline is
/// under the row.
pub fn settings_row_begin(ctx: *Context, src: Source, options: RowOptions) Error!Row {
    const id = try ctx.make_id(src, options.key);
    const control = ymui.id.make(id, control_src(), .none);
    const row_box = ctx.box_of(id);
    const row_width = if (row_box) |box| box.width else px(ctx, PAGE_WIDTH_MAX, 80);
    const measured = options.control_width orelse
        if (ctx.box_of(control)) |box| box.width else 0;
    // The choice reads the last layout: a new width needs one more frame to settle.
    for ([_]f32{ row_width, measured }, 0..) |width, slot| {
        const last = try ctx.state(f32, id, @intCast(slot), 0);
        if (last.* != width) {
            last.* = width;
            ctx.refresh(@src());
        }
    }
    const room = px(ctx, CONTROL_GAP + TEXT_WIDTH_MIN, 20);
    const stacked = options.title.len > 0 and measured + room > row_width;
    const gap = px(ctx, if (stacked) STACK_GAP else CONTROL_GAP, if (stacked) 0 else 2);
    // A whole width for the text beside the control: Clay compresses a grow column that its
    // text overfills only to within its epsilon (0.01), and that fraction moves the control off
    // the cell grid, where a press on its first cell misses it.
    // 0: no limit (the kit's `width_max`).
    const text_width: f32 = if (row_box != null and !stacked and measured > 0)
        @max(1, @floor(row_width - measured - gap))
    else
        0;
    try open_exact(ctx, id, .{
        .tag = options.tag,
        .direction = if (stacked) .column else .row,
        .width = .grow,
        .fill = if (options.lit) .selection else .none,
        .border = .thin,
        .border_color = .border,
        .border_sides = .{ .left = false, .right = false, .top = false },
        .height_min = px(ctx, ROW_HEIGHT_MIN, 1),
    }, .{
        .top = px_u16(ctx, 10, 0),
        .bottom = px_u16(ctx, 10, 1),
        .gap = @intFromFloat(gap),
    });
    var reset = false;
    if (options.title.len > 0) {
        const text_id = try ctx.make_id(@src(), .none);
        try open_exact(ctx, text_id, .{
            .direction = .column,
            .width = .grow,
            .width_max = text_width,
        }, .{
            .gap = px_u16(ctx, 3, 0),
        });
        const line_id = try ctx.make_id(@src(), .none);
        try open_exact(ctx, line_id, .{
            .width = .grow,
            .align_y = .center,
            .height_min = px(ctx, LINE_HEIGHT_MIN, 1),
        }, .{ .gap = px_u16(ctx, 6, 1) });
        _ = try ymui.label(ctx, @src(), options.title, .{ .tag = options.title_tag });
        if (options.dirty) reset = try reset_button(ctx);
        ctx.close();
        if (options.description.len > 0) {
            _ = try ymui.label(ctx, @src(), options.description, .{
                .role = .small,
                .color = .muted,
            });
        }
        ctx.close();
    }
    const made = try ctx.make_id(control_src(), .none);
    assert(made == control);
    try open_exact(ctx, made, .{
        .width = if (options.title.len == 0) .grow else .fit,
        .align_y = .center,
        .height_min = px(ctx, LINE_HEIGHT_MIN, 1),
    }, .{ .gap = px_u16(ctx, 8, 1) });
    return .{ .id = id, .reset = reset, .stacked = stacked };
}

pub fn settings_row_end(ctx: *Context) void {
    ctx.close(); // the controls
    ctx.close(); // the row
}

/// The reset icon of a row: a muted glyph, a fill on hover, a tab stop before the control.
fn reset_button(ctx: *Context) Error!bool {
    const id = try ctx.make_id(@src(), .none);
    const hit = try ymui.element.interact(ctx, @src(), id, .{});
    const side = px(ctx, 20, 2);
    try ymui.element.box_open(ctx, id, .{
        .tag = "settings_reset",
        .semantic = .button,
        .accessible_label = RESET_TIP,
        .width = .{ .fixed = side },
        .height = .{ .fixed = side },
        .align_x = .center,
        .align_y = .center,
        .radius = .inner,
        .fill = if (hit.hovered or hit.ring) .hover else .none,
        .border = if (hit.ring) .thin else .none,
        .border_color = .focus,
        .overlay_border = true,
    });
    try ymui.tooltip(ctx, id, RESET_TIP, .below);
    _ = try ymui.label(ctx, @src(), RESET_ICON.glyph(), .{
        .icon = RESET_ICON,
        .icon_size = .small,
        .color = if (hit.hovered) .strong else .muted,
        .wrap = .none,
    });
    ymui.box_end(ctx);
    return hit.fired();
}

/// The open list of the select fields of a page: at most one shows.
pub const Select = struct {
    /// The field whose list shows; `.none`: no list.
    open: Id = .none,
    /// The lit row of the list.
    cursor: u32 = 0,
};

pub const SelectOptions = struct {
    key: Key = .none,
    tag: []const u8 = "",
    width: f32 = SELECT_WIDTH,
    /// The text of the field; empty: the selected item's.
    text: []const u8 = "",
    disabled: bool = false,
};

fn list_src() Source {
    return @src();
}

/// A field that opens a list of `items` under it. A click, Enter or Space opens the list; in
/// it, Up, Down and Tab move the lit row (Tab never leaves the list), Enter or Space picks it,
/// and Escape or a click outside closes it. Returns the index of a picked item.
pub fn select(
    ctx: *Context,
    src: Source,
    state: *Select,
    items: []const []const u8,
    selected: ?u32,
    options: SelectOptions,
) Error!?u32 {
    assert(items.len <= LIST_ITEMS_MAX);
    if (selected) |at| assert(at < items.len);
    const count: u32 = @intCast(items.len);
    const id = try ctx.make_id(src, options.key);
    var picked: ?u32 = null;
    if (state.open == id) picked = list_keys(ctx, state, id, count);
    const hit = try ymui.element.interact(ctx, src, id, .{ .disabled = options.disabled });
    if (hit.fired()) {
        if (state.open == id) {
            state.open = .none;
        } else if (count > 0) {
            state.open = id;
            state.cursor = selected orelse 0;
        }
        ctx.refresh(@src());
    }
    const shown = if (options.text.len > 0)
        options.text
    else if (selected) |at| items[at] else "";
    const open = state.open == id;
    try open_exact(ctx, id, .{
        .tag = options.tag,
        .semantic = .button,
        .accessible_label = shown,
        .states = hit.states(open, options.disabled),
        .width = .{ .fixed = px(ctx, options.width, 16) },
        .height = .{ .fixed = px(ctx, 28, 1) },
        .align_y = .center,
        .padding_x = .sm,
        .gap = .sm,
        // The reference's field: lit while open or under the pointer, a 6 px radius.
        .fill = if (open or hit.hovered) .selection else .input,
        .border = .thin,
        .border_color = if (hit.ring) .focus else if (open) .border_focus else .border,
        .radius = .round,
        .clip_x = true,
        .overlay_border = true,
    }, .{
        // The value starts 8 px in; the chevron's 14 px box ends 6 px before the right edge.
        .left = px_u16(ctx, 8, 1),
        .right = px_u16(ctx, 6, 1),
        .gap = px_u16(ctx, 6, 1),
    });
    _ = try ymui.label(ctx, @src(), shown, .{
        .tag = "select_value",
        .color = if (options.disabled) .faint else .text,
        .wrap = .none,
    });
    try ymui.spacer(ctx, @src(), .none);
    const chevron: ymui.command.Icon = .chevron_down;
    _ = try ymui.label(ctx, @src(), chevron.glyph(), .{
        .tag = "select_chevron",
        .icon = chevron,
        .icon_size = .medium,
        .color = .muted,
        .wrap = .none,
    });
    if (state.open == id) {
        if (try list(ctx, state, id, items, options.width)) |at| picked = at;
    }
    ymui.box_end(ctx);
    if (picked != null) {
        state.open = .none;
        ctx.focus = id;
        ctx.refresh(@src());
    }
    return picked;
}

/// The most items a select lists.
pub const LIST_ITEMS_MAX = 4096;

/// The keys of an open list while its field holds the focus; another focus closes the list.
fn list_keys(ctx: *Context, state: *Select, field: Id, count: u32) ?u32 {
    assert(state.open == field);
    if (ctx.focus != field or count == 0) {
        state.open = .none;
        return null;
    }
    const last = count - 1;
    state.cursor = @min(state.cursor, last);
    var picked: ?u32 = null;
    for (ctx.frame_events()) |*event| {
        if (event.handled or state.open != field) continue;
        switch (event.data) {
            .key => |key| {
                if (key.mods.ctrl or key.mods.super or key.mods.alt) continue;
                switch (key.code) {
                    .up => state.cursor -|= 1,
                    .down => state.cursor = @min(last, state.cursor + 1),
                    .tab => if (key.mods.shift) {
                        state.cursor = if (state.cursor == 0) last else state.cursor - 1;
                    } else {
                        state.cursor = if (state.cursor == last) 0 else state.cursor + 1;
                    },
                    .enter => picked = state.cursor,
                    .codepoint => if (key.codepoint == ' ') {
                        picked = state.cursor;
                    } else continue,
                    .escape => state.open = .none,
                    else => continue,
                }
                ctx.handle(event, @src());
                ctx.refresh(@src());
            },
            .mouse => |mouse| {
                if (mouse.button != .left or mouse.action != .press) continue;
                const card = ymui.id.make(field, list_src(), .none);
                const inside_card = if (ctx.box_of(card)) |box|
                    box.contains(mouse.position)
                else
                    false;
                const inside_field = if (ctx.box_of(field)) |box|
                    box.contains(mouse.position)
                else
                    false;
                if (!inside_card and !inside_field) {
                    state.open = .none;
                    ctx.refresh(@src());
                }
            },
            else => {},
        }
    }
    return picked;
}

/// The list card under an open field; returns a clicked item.
fn list(
    ctx: *Context,
    state: *Select,
    field: Id,
    items: []const []const u8,
    field_width: f32,
) Error!?u32 {
    assert(state.open == field);
    const count: u32 = @intCast(items.len);
    const inset: f32 = @floatFromInt(ctx.metrics.space(.sm));
    var width = px(ctx, field_width, 16);
    for (items) |item| width = @max(width, ctx.text_size(.ui, item).width + 3 * inset);
    _ = try ymui.layer_begin(ctx, list_src(), .{ .placement = .below, .card = .{
        .tag = "settings_select_list",
        .direction = .column,
        .padding = .xs,
        .width = .{ .fixed = width },
        .fill = .surface,
        .border = .thin,
        .border_color = .border_focus,
        .radius = .card,
    } });
    defer ymui.layer_end(ctx);
    const row_height = px(ctx, 26, 1);
    const window = try ymui.scroll.scroll_list_begin(ctx, @src(), count, .{
        .rows = @intCast(@min(count, LIST_ROWS_MAX)),
        .row_height = row_height,
        .reveal = state.cursor,
    });
    defer ymui.scroll.scroll_list_end(ctx);
    var picked: ?u32 = null;
    for (items[window.first..window.end], window.first..) |item, index| {
        const at: u32 = @intCast(index);
        const id = try ctx.make_id(@src(), .{ .number = at });
        const hit = try ymui.element.interact(ctx, @src(), id, .{ .tab = null });
        if (hit.clicked) picked = at;
        const lit = state.cursor == at;
        try ymui.element.box_open(ctx, id, .{
            .tag = if (lit) "settings_select_lit" else "settings_select_item",
            .semantic = .list_item,
            .accessible_label = item,
            .width = .grow,
            .height = .{ .fixed = row_height },
            .align_y = .center,
            .padding_x = .sm,
            .radius = .inner,
            .clip_x = true,
            .fill = if (lit) .selection else if (hit.hovered) .hover else .none,
        });
        _ = try ymui.label(ctx, @src(), item, .{
            .color = if (lit) .strong else .text,
            .wrap = .none,
        });
        ymui.box_end(ctx);
    }
    return picked;
}

pub const SegmentedOptions = ymui.component.SegmentedOptions;

/// One choice of a few options in a frame, as `ymui.segmented`, but the frame takes no clicks:
/// the frame reads its events first and its box holds every option, so a frame that took the
/// press would hold the capture and no option would see its click. True when `selected` changed.
pub fn segmented(
    ctx: *Context,
    src: Source,
    options_text: []const []const u8,
    selected: *u32,
    options: SegmentedOptions,
) Error!bool {
    assert(options_text.len > 0);
    assert(selected.* < options_text.len);
    const element = ymui.element;
    const count: u32 = @intCast(options_text.len);
    const id = try ctx.make_id(src, options.key);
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
