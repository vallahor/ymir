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
/// The width of a value field (fonts, voice model, worker profiles, skills).
pub const VALUE_FIELD_WIDTH: f32 = 240;
/// Minimum width of a value field on a narrow page.
pub const VALUE_FIELD_WIDTH_MIN: f32 = 80;
/// The width of a select field.
pub const SELECT_WIDTH: f32 = 150;
/// Duration a jumped-to settings row stays highlighted after search navigation.
pub const FLASH_MS: u64 = 1600;
/// A row's text keeps this much beside its control, else the control goes under the text.
const TEXT_WIDTH_MIN: f32 = 160;

/// Fit a value field to the available page width (reference: src/gui/app_settings.odin:36).
pub fn field_width(ctx: *const Context, page_width: f32) f32 {
    const scale = if (ctx.metrics.unit == .pixel) ctx.metrics.line / 20 else 1;
    const min_w = if (ctx.metrics.unit == .pixel) VALUE_FIELD_WIDTH_MIN * scale else 12;
    const target_w = if (ctx.metrics.unit == .pixel) VALUE_FIELD_WIDTH * scale else 24;
    return @max(@min(target_w, page_width), min_w);
}

pub const WordCut = struct {
    text: []const u8,
    cut: bool,
};

/// Shorten one unbreakable word (no spaces) wider than `room`.
/// Paths keep their end (with leading "…"); other text keeps its start (with trailing "…").
/// Cuts only on UTF-8 codepoint boundaries (reference: src/gui/app_settings.odin:108).
pub fn word_cut(
    ctx: *const Context,
    role: ymui.metrics.TextRole,
    text: []const u8,
    room: f32,
    buf: []u8,
) WordCut {
    if (text.len == 0 or room <= 0) return .{ .text = text, .cut = false };
    if (std.mem.findScalar(u8, text, ' ') != null) return .{ .text = text, .cut = false };
    if (ctx.text_size(role, text).width <= room) return .{ .text = text, .cut = false };
    const ellipsis = "…";
    const left = room - ctx.text_size(role, ellipsis).width;
    if (left <= 0 or buf.len < ellipsis.len) return .{ .text = text, .cut = false };
    if (std.mem.findScalar(u8, text, '/') != null) {
        var k: usize = text.len;
        while (k > 0 and ctx.text_size(role, text[k - 1 ..]).width <= left) {
            k -= 1;
        }
        // Advance to next UTF-8 codepoint start boundary.
        while (k < text.len and (text[k] & 0xc0) == 0x80) {
            k += 1;
        }
        const tail = text[k..];
        const max_tail = buf.len - ellipsis.len;
        const clamped = if (tail.len > max_tail) blk: {
            var start = tail.len - max_tail;
            while (start < tail.len and (tail[start] & 0xc0) == 0x80) start += 1;
            break :blk tail[start..];
        } else tail;
        @memcpy(buf[0..ellipsis.len], ellipsis);
        @memcpy(buf[ellipsis.len..][0..clamped.len], clamped);
        return .{ .text = buf[0 .. ellipsis.len + clamped.len], .cut = true };
    }
    var n: usize = 0;
    var index: usize = 0;
    while (index < text.len) {
        const seq_len = std.unicode.utf8ByteSequenceLength(text[index]) catch 1;
        const next = @min(text.len, index + seq_len);
        if (next > buf.len - ellipsis.len) break;
        if (ctx.text_size(role, text[0..next]).width > left) break;
        n = next;
        index = next;
    }
    @memcpy(buf[0..n], text[0..n]);
    @memcpy(buf[n..][0..ellipsis.len], ellipsis);
    return .{ .text = buf[0 .. n + ellipsis.len], .cut = true };
}
const CONTROL_GAP: f32 = 24;
const STACK_GAP: f32 = 8;
const ROW_HEIGHT_MIN: f32 = 36;
const LINE_HEIGHT_MIN: f32 = 28;
const LIST_ROWS_MAX: u32 = 10;
const WHEEL_LINES: f32 = 3;

/// A length in logical pixels in the frame's unit; `cells`: the length in a cell frame.
pub fn px(ctx: *const Context, pixels: f32, cells: f32) f32 {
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
        // Settings has a continuous page in the GUI. Keep the row step for cell layouts.
        const lines = if (ctx.metrics.unit == .pixel) 1 else WHEEL_LINES;
        scroll.offset += @as(f32, @floatFromInt(rows)) * lines * ctx.metrics.line;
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
    control_below: bool = false,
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
    // The choice reads the last layout: a new width needs one more frame to settle. A new
    // window width also needs one: the row's box of the last layout has the old width.
    for ([_]f32{ row_width, measured, ctx.metrics.size.width }, 0..) |width, slot| {
        const last = try ctx.state(f32, id, @intCast(slot), 0);
        if (last.* != width) {
            last.* = width;
            ctx.refresh(@src());
        }
    }
    const room = px(ctx, CONTROL_GAP + TEXT_WIDTH_MIN, 20);
    const stacked = options.control_below or
        (options.title.len > 0 and measured + room > row_width);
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
        var title_buf: [512]u8 = undefined;
        const shown_title = if (ctx.metrics.unit == .pixel and row_box != null)
            word_cut(ctx, .ui, options.title, row_width / 2, &title_buf)
        else
            WordCut{ .text = options.title, .cut = false };
        const title_id = try ymui.label(
            ctx,
            @src(),
            shown_title.text,
            .{ .tag = options.title_tag },
        );
        if (shown_title.cut) try ymui.Tooltip.new(title_id)
            .text(options.title)
            .side(.below)
            .show(ctx);
        if (options.dirty) reset = try reset_button(ctx);
        ctx.close();
        if (options.description.len > 0) {
            var desc_buf: [512]u8 = undefined;
            const desc_room = if (text_width > 0) text_width else row_width;
            const desc_min = @max(desc_room, px(ctx, TEXT_WIDTH_MIN, 20));
            const shown_desc = if (ctx.metrics.unit == .pixel and row_box != null)
                word_cut(ctx, .small, options.description, desc_min, &desc_buf)
            else
                WordCut{ .text = options.description, .cut = false };
            _ = try ymui.label(ctx, @src(), shown_desc.text, .{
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

pub const NoteOptions = struct {
    key: Key = .none,
    tag: []const u8 = "",
    color: ymui.command.ColorToken = .muted,
    indent: f32 = 0,
    gap_bottom: f32 = 6,
};

/// Small wrapped text across the settings page (reference: src/gui/app_settings.odin:135).
pub fn note(ctx: *Context, src: Source, text: []const u8, options: NoteOptions) Error!void {
    const id = try ctx.make_id(src, options.key);
    try open_exact(ctx, id, .{
        .tag = options.tag,
        .width = .grow,
    }, .{
        .left = px_u16(ctx, options.indent, options.indent),
        .top = px_u16(ctx, 4, 0),
        .bottom = px_u16(ctx, options.gap_bottom, 0),
    });
    _ = try ymui.label(ctx, @src(), text, .{
        .role = .small,
        .color = options.color,
    });
    ctx.close();
}

pub const StepperOptions = struct {
    key: Key = .none,
    less_tag: []const u8 = "",
    more_tag: []const u8 = "",
    less_label: []const u8 = "Decrease",
    more_label: []const u8 = "Increase",
};

/// Bounded decrease/increase stepper control (reference: src/gui/app_settings.odin:144).
pub fn stepper(
    ctx: *Context,
    src: Source,
    value_text: []const u8,
    can_down: bool,
    can_up: bool,
    options: StepperOptions,
) Error!i8 {
    _ = try ymui.row_begin(ctx, src, .{
        .key = options.key,
        .gap = .sm,
        .align_y = .center,
    });
    defer ymui.row_end(ctx);
    const less = try ymui.IconButton.button(ctx, @src(), .chevron_down, .{
        .size = .medium,
        .tag = options.less_tag,
        .accessible_label = options.less_label,
        .tooltip_text = options.less_label,
        .disabled = !can_down,
    });
    _ = try ymui.box_begin(ctx, @src(), .{
        .width = .{ .fixed = px(ctx, 64, 6) },
        .height = .{ .fixed = px(ctx, 28, 1) },
        .align_x = .center,
        .align_y = .center,
    });
    _ = try ymui.label(ctx, @src(), value_text, .{ .wrap = .none });
    ymui.box_end(ctx);
    const more = try ymui.IconButton.button(ctx, @src(), .chevron_up, .{
        .size = .medium,
        .tag = options.more_tag,
        .accessible_label = options.more_label,
        .tooltip_text = options.more_label,
        .disabled = !can_up,
    });
    if (less) return -1;
    if (more) return 1;
    return 0;
}

pub const TextButton = struct {
    key: Key = .none,
    tag: []const u8,
    kind: enum { action, profile } = .action,
    size: ymui.metrics.ControlSize = .medium,
    style: ymui.style.StyleId = .subtle,
    on: bool = false,
    disabled: bool = false,
};

/// Measure the complete label in the same font it draws with. Both sides use one inset.
pub fn text_button(
    ctx: *Context,
    src: Source,
    text: []const u8,
    options: TextButton,
) Error!bool {
    assert(text.len > 0);
    const id = try ctx.make_id(src, options.key);
    const hit = try ymui.element.interact(ctx, src, id, .{ .disabled = options.disabled });
    const states = hit.states(options.on, options.disabled);
    const resolved = try ymui.element.resolve_hover(ctx, src, id, options.style, states);
    const pixel = ctx.metrics.unit == .pixel;
    const padding: ymui.metrics.Space = if (pixel) switch (options.kind) {
        .action => .lg,
        .profile => .row_gap,
    } else .xs;
    try ymui.element.styled_open(ctx, id, resolved, .{
        .tag = options.tag,
        .semantic = .button,
        .accessible_label = text,
        .width = .fit,
        .height = if (pixel) .{ .fixed = ctx.metrics.control_height(options.size) } else .fit,
        .padding_x = padding,
        .align_x = .center,
        .align_y = .center,
        .overlay_border = true,
    });
    defer ymui.box_end(ctx);
    _ = try ymui.label(ctx, src, text, .{
        .color = resolved.text(),
        .mods = resolved.focus_mark(&ctx.metrics),
        .wrap = .none,
    });
    return hit.fired();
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
    try ymui.Tooltip.new(id).text(RESET_TIP).side(.below).show(ctx);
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
    pub const FILTER_BYTES_MAX = 64;
    /// The field whose list shows; `.none`: no list.
    open: Id = .none,
    /// The floating card id of the open list, for outside-click dismissal.
    card: Id = .none,
    /// The lit row of the list (within the filtered rows).
    cursor: u32 = 0,
    /// Case-insensitive text filter typed while the list is open.
    filter_bytes: [FILTER_BYTES_MAX]u8 = undefined,
    filter_len: u8 = 0,

    pub fn filter(sel: *const Select) []const u8 {
        return sel.filter_bytes[0..sel.filter_len];
    }

    pub fn clear_filter(sel: *Select) void {
        sel.filter_len = 0;
    }

    pub fn close(sel: *Select) void {
        sel.open = .none;
        sel.card = .none;
        sel.cursor = 0;
        sel.filter_len = 0;
    }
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
    if (state.open == id) picked = list_keys(ctx, state, id, items);
    const hit = try ymui.element.interact(ctx, src, id, .{ .disabled = options.disabled });
    if (hit.fired()) {
        if (state.open == id) {
            state.close();
        } else if (count > 0) {
            state.open = id;
            state.cursor = selected orelse 0;
            state.clear_filter();
        }
        ctx.refresh(@src());
    }
    const shown = if (options.text.len > 0)
        options.text
    else if (selected) |at| items[at] else "";
    const open = state.open == id;
    const min_w = px(ctx, VALUE_FIELD_WIDTH_MIN, 12);
    const avail_w = @max(min_w, ctx.metrics.size.width - px(ctx, 48, 4));
    const fixed_w = @min(px(ctx, options.width, 16), avail_w);
    try open_exact(ctx, id, .{
        .tag = options.tag,
        .semantic = .button,
        .accessible_label = shown,
        .states = hit.states(open, options.disabled),
        .width = .{ .fixed = fixed_w },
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
        state.close();
        ctx.focus = id;
        ctx.refresh(@src());
    }
    return picked;
}

/// The most items a select lists.
pub const LIST_ITEMS_MAX = 4096;

/// Case-insensitive substring match for select dropdown filtering.
pub fn filter_matches(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i..][0..needle.len], needle)) return true;
    }
    return false;
}

fn collect_filtered(
    items: []const []const u8,
    query: []const u8,
    out: *[LIST_ITEMS_MAX]u32,
) []const u32 {
    var count: usize = 0;
    for (items, 0..) |item, idx| {
        if (count == LIST_ITEMS_MAX) break;
        if (filter_matches(item, query)) {
            out[count] = @intCast(idx);
            count += 1;
        }
    }
    return out[0..count];
}

fn append_filter_codepoint(state: *Select, cp: u21) bool {
    var encoded: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(cp, &encoded) catch return false;
    if (state.filter_len + n > Select.FILTER_BYTES_MAX) return false;
    @memcpy(state.filter_bytes[state.filter_len..][0..n], encoded[0..n]);
    state.filter_len += @intCast(n);
    state.cursor = 0;
    return true;
}

fn pop_filter_codepoint(state: *Select) bool {
    if (state.filter_len == 0) return false;
    var len: usize = state.filter_len - 1;
    while (len > 0 and (state.filter_bytes[len] & 0xc0) == 0x80) len -= 1;
    state.filter_len = @intCast(len);
    state.cursor = 0;
    return true;
}

/// The keys of an open list while its field holds the focus; another focus closes the list.
fn list_keys(ctx: *Context, state: *Select, field: Id, items: []const []const u8) ?u32 {
    assert(state.open == field);
    if (ctx.focus != field or items.len == 0) {
        state.close();
        return null;
    }
    var indices_buf: [LIST_ITEMS_MAX]u32 = undefined;
    var matched = collect_filtered(items, state.filter(), &indices_buf);
    if (matched.len > 0) {
        state.cursor = @min(state.cursor, @as(u32, @intCast(matched.len - 1)));
    } else {
        state.cursor = 0;
    }
    var picked: ?u32 = null;
    for (ctx.frame_events()) |*event| {
        if (event.handled or state.open != field) continue;
        switch (event.data) {
            .key => |key| {
                if (key.mods.ctrl or key.mods.super or key.mods.alt) continue;
                switch (key.code) {
                    .up => if (matched.len > 0) {
                        state.cursor -|= 1;
                    },
                    .down => if (matched.len > 0) {
                        state.cursor = @min(@as(u32, @intCast(matched.len - 1)), state.cursor + 1);
                    },
                    .tab => if (matched.len > 0) {
                        const last: u32 = @intCast(matched.len - 1);
                        if (key.mods.shift) {
                            state.cursor = if (state.cursor == 0) last else state.cursor - 1;
                        } else {
                            state.cursor = if (state.cursor == last) 0 else state.cursor + 1;
                        }
                    },
                    .enter => if (matched.len > 0) {
                        picked = matched[state.cursor];
                    },
                    .backspace => {
                        _ = pop_filter_codepoint(state);
                        matched = collect_filtered(items, state.filter(), &indices_buf);
                    },
                    .codepoint => if (key.codepoint == ' ' and state.filter_len == 0) {
                        if (matched.len > 0) picked = matched[state.cursor];
                    } else if (key.codepoint >= 0x20 and key.codepoint != 0x7f) {
                        _ = append_filter_codepoint(state, key.codepoint);
                        matched = collect_filtered(items, state.filter(), &indices_buf);
                    } else continue,
                    .escape => if (state.filter_len > 0) {
                        state.clear_filter();
                        state.cursor = 0;
                        matched = collect_filtered(items, state.filter(), &indices_buf);
                    } else {
                        state.close();
                    },
                    else => continue,
                }
                ctx.handle(event, @src());
                ctx.refresh(@src());
            },
            .mouse => |mouse| {
                if (mouse.button != .left or mouse.action != .press) continue;
                const card = if (state.card != .none)
                    state.card
                else
                    ymui.id.make(field, list_src(), .none);
                const inside_card = if (ctx.box_of(card)) |box|
                    box.contains(mouse.position)
                else
                    false;
                const inside_field = if (ctx.box_of(field)) |box|
                    box.contains(mouse.position)
                else
                    false;
                if (!inside_card and !inside_field) {
                    state.close();
                    ctx.refresh(@src());
                }
            },
            else => {},
        }
    }
    return picked;
}

/// Choose above/below placement for a select dropdown within the viewport bounds
/// (reference: src/gui/app_settings.odin:232).
pub fn select_placement(
    ctx: *const Context,
    field: Id,
    visible_rows: u32,
    row_height: f32,
    extra_height: f32,
) ymui.layer.Placement {
    const box = ctx.box_of(field) orelse return .below;
    const popup_h = @as(f32, @floatFromInt(visible_rows)) * row_height + extra_height;
    const margin = px(ctx, 8, 1);
    const fits_below = box.y + box.height + popup_h <= ctx.metrics.size.height - margin;
    if (!fits_below and box.y - popup_h >= margin) return .above;
    return .below;
}

/// The list card under (or above) an open field with text filter; returns a clicked item index.
fn list(
    ctx: *Context,
    state: *Select,
    field: Id,
    items: []const []const u8,
    select_width: f32,
) Error!?u32 {
    assert(state.open == field);
    var indices_buf: [LIST_ITEMS_MAX]u32 = undefined;
    const matched = collect_filtered(items, state.filter(), &indices_buf);
    const count: u32 = @intCast(matched.len);
    const inset: f32 = @floatFromInt(ctx.metrics.space(.sm));
    var width = @max(px(ctx, select_width, 16), px(ctx, 200, 16));
    for (items) |item| width = @max(width, ctx.text_size(.ui, item).width + 3 * inset);
    const max_w = @max(px(ctx, 120, 16), ctx.metrics.size.width - px(ctx, 16, 2));
    width = @min(width, max_w);
    const row_height = px(ctx, 26, 1);
    const visible_rows: u32 = @intCast(@max(1, @min(count, LIST_ROWS_MAX)));
    const show_filter = ctx.metrics.unit == .pixel or state.filter_len > 0;
    const extra_h = if (show_filter) px(ctx, 36, 2) else px(ctx, 12, 1);
    const placement = select_placement(ctx, field, visible_rows, row_height, extra_h);
    const card_id = try ymui.Overlay.new()
        .placement(placement)
        .card(.{
            .tag = "settings_select_list",
            .direction = .column,
            .padding = .xs,
            .gap = .xs,
            .width = .{ .fixed = width },
            .fill = .surface,
            .border = .thin,
            .border_color = .border_focus,
            .radius = .card,
        })
        .begin(ctx, list_src());
    defer ymui.Overlay.end(ctx);
    state.card = card_id;
    // Keep focus on the opener field when clicking inside the list so release picks the item.
    if (ctx.target_of(card_id)) |target| {
        if (ctx.take_focus(target)) ctx.focus = field;
    }
    if (show_filter) {
        _ = try ymui.row_begin(ctx, @src(), .{
            .tag = "settings_select_filter",
            .width = .grow,
            .height = .{ .fixed = px(ctx, 24, 1) },
            .padding_x = .sm,
            .align_y = .center,
            .fill = .input,
            .border = .thin,
            .border_color = .border,
            .radius = .inner,
            .clip_x = true,
        });
        if (state.filter_len > 0) {
            _ = try ymui.label(ctx, @src(), state.filter(), .{ .wrap = .none });
        } else {
            _ = try ymui.label(ctx, @src(), "Filter", .{ .color = .faint_text, .wrap = .none });
        }
        ymui.row_end(ctx);
    }
    if (count == 0) {
        _ = try ymui.label(ctx, @src(), "No matches", .{
            .tag = "settings_select_empty",
            .color = .muted,
            .role = .small,
            .wrap = .none,
        });
        return null;
    }
    const window = try ymui.scroll.scroll_list_begin(ctx, @src(), count, .{
        .rows = @intCast(@min(count, LIST_ROWS_MAX)),
        .row_height = row_height,
        .reveal = state.cursor,
    });
    defer ymui.scroll.scroll_list_end(ctx);
    var picked: ?u32 = null;
    for (matched[window.first..window.end], window.first..) |orig_index, filtered_idx| {
        const item = items[orig_index];
        const at: u32 = @intCast(filtered_idx);
        const id = try ctx.make_id(@src(), .{ .number = orig_index });
        var hovered = false;
        if (ctx.target_of(id)) |target| {
            // Rows take clicks, not focus: mouse press must not steal focus from the opener field.
            if (ymui.element.clicked(ctx, @src(), target)) picked = orig_index;
            hovered = ctx.hovered(target);
        }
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
            .fill = if (lit) .selection else if (hovered) .hover else .none,
        });
        _ = try ymui.label(ctx, @src(), item, .{
            .color = if (lit) .strong else .text,
            .wrap = .none,
        });
        ymui.box_end(ctx);
    }
    return picked;
}

// reference: src/gui/app_settings.odin:36, :108 (set_field_w, set_word_cut)
test "settings controls: word_cut preserves path ends and field_width clamps to page width" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const ctx = try ymui.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var screen: ymui.testing.Testing = .init(gpa, .pixels(.{ .width = 800, .height = 600 }, 1));
    defer screen.deinit();

    const Probe = struct {
        checked: bool = false,
        pub fn run(p: *@This(), c: *Context) Error!void {
            std.debug.assert(field_width(c, 400) == VALUE_FIELD_WIDTH);
            std.debug.assert(field_width(c, 160) == 160);
            std.debug.assert(field_width(c, 40) == VALUE_FIELD_WIDTH_MIN);

            var buf: [64]u8 = undefined;
            const spaced = word_cut(c, .ui, "two words here", 20, &buf);
            std.debug.assert(!spaced.cut and std.mem.eql(u8, spaced.text, "two words here"));

            const path = "/Users/vallahor/projects/ymir/ui/app/SettingsPages.zig";
            const cut_path = word_cut(c, .ui, path, 160, &buf);
            std.debug.assert(cut_path.cut);
            std.debug.assert(std.mem.startsWith(u8, cut_path.text, "…"));
            std.debug.assert(std.mem.endsWith(u8, cut_path.text, "SettingsPages.zig"));
            std.debug.assert(std.unicode.utf8ValidateSlice(cut_path.text));

            const long_word = "supercalifragilisticexpialidocious";
            const cut_word = word_cut(c, .ui, long_word, 90, &buf);
            std.debug.assert(cut_word.cut);
            std.debug.assert(std.mem.endsWith(u8, cut_word.text, "…"));
            std.debug.assert(std.mem.startsWith(u8, cut_word.text, "super"));
            std.debug.assert(std.unicode.utf8ValidateSlice(cut_word.text));
            p.checked = true;
        }
    };
    var probe: Probe = .{};
    _ = try screen.settle(ctx, &probe);
    try testing.expect(probe.checked);
}

// reference: src/gui/app_settings.odin:194, :232 (set_select, set_select_post)
test "settings controls: select filters case-insensitively; Escape clears filter first" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const ctx = try ymui.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var screen: ymui.testing.Testing = .init(gpa, .pixels(.{ .width = 600, .height = 400 }, 1));
    defer screen.deinit();

    try testing.expect(filter_matches("Claude Sonnet", "son"));
    try testing.expect(!filter_matches("Claude Sonnet", "opus"));

    const Probe = struct {
        sel: Select = .{},
        picked: ?u32 = null,
        pub fn run(p: *@This(), c: *Context) Error!void {
            _ = try ymui.column_begin(c, @src(), .{
                .width = .grow,
                .height = .grow,
                .padding = .md,
            });
            defer ymui.column_end(c);
            const items = [_][]const u8{ "Alpha", "Beta", "Gamma" };
            if (try select(c, @src(), &p.sel, &items, 0, .{ .tag = "sel_test" })) |at| {
                p.picked = at;
            }
        }
    };
    var probe: Probe = .{};
    _ = try screen.settle(ctx, &probe);
    try screen.click_tag(ctx, "sel_test");
    _ = try screen.settle(ctx, &probe);
    try testing.expect(ctx.find_tag("settings_select_list") != null);

    // Typing filters the list; non-matching shows "No matches".
    try screen.write_text("zz");
    _ = try screen.settle(ctx, &probe);
    try testing.expectEqualStrings("zz", probe.sel.filter());
    try testing.expect(ctx.find_tag("settings_select_empty") != null);

    // First Escape clears filter while keeping the list open.
    try screen.press_key(.escape, .{});
    _ = try screen.settle(ctx, &probe);
    try testing.expectEqualStrings("", probe.sel.filter());
    try testing.expect(ctx.find_tag("settings_select_list") != null);

    // Filter to "gam" and press Enter to pick index 2 ("Gamma").
    try screen.write_text("gam");
    _ = try screen.settle(ctx, &probe);
    try screen.press_key(.enter, .{});
    _ = try screen.settle(ctx, &probe);
    try testing.expectEqual(@as(?u32, 2), probe.picked);
    try testing.expect(ctx.find_tag("settings_select_list") == null);
}

// reference: src/gui/app_settings.odin:194 (set_select mouse press + release in separate frames)
test "settings controls: clicking a dropdown item across separate press and release frames picks it" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const ctx = try ymui.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var screen: ymui.testing.Testing = .init(gpa, .pixels(.{ .width = 600, .height = 400 }, 1));
    defer screen.deinit();

    const Probe = struct {
        sel: Select = .{},
        selected: u32 = 0,
        pub fn run(p: *@This(), c: *Context) Error!void {
            _ = try ymui.column_begin(c, @src(), .{
                .width = .grow,
                .height = .grow,
                .padding = .md,
            });
            defer ymui.column_end(c);
            const items = [_][]const u8{ "adaptive (default)", "off", "low", "medium", "high" };
            if (try select(c, @src(), &p.sel, &items, p.selected, .{ .tag = "thinking_sel" })) |at| {
                p.selected = at;
            }
        }
    };
    var probe: Probe = .{};
    _ = try screen.settle(ctx, &probe);
    try screen.click_tag(ctx, "thinking_sel");
    _ = try screen.settle(ctx, &probe);
    try testing.expect(ctx.find_tag("settings_select_list") != null);

    // Click the first non-lit item ("off", index 1) with press and release in separate frames.
    const item_id = ctx.find_tag("settings_select_item") orelse return error.MissingItem;
    const item_pos = (ctx.box_of(item_id) orelse return error.MissingBox).center();
    try screen.push(.{ .mouse = .{ .action = .press, .button = .left, .position = item_pos } });
    _ = try screen.settle(ctx, &probe);
    try testing.expect(ctx.find_tag("settings_select_list") != null);
    try screen.push(.{ .mouse = .{ .action = .release, .button = .left, .position = item_pos } });
    _ = try screen.settle(ctx, &probe);

    try testing.expectEqual(@as(u32, 1), probe.selected);
    try testing.expect(ctx.find_tag("settings_select_list") == null);
}
