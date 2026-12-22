//! A Settings row: the title (with a reset icon while the value is not the default) and the
//! wrapped description at the left, then the controls that the caller declares between `begin`
//! and `end`. A hairline is under the row. A control too wide to leave the text its room goes
//! under the text. `SettingsRow.new("Theme").description(note).dirty(changed).begin(ctx, @src())`.

const std = @import("std");
const command = @import("ymui").command;
const context = @import("ymui").context;
const element = @import("ymui").element;
const event = @import("ymui").event;
const id_file = @import("ymui").id;
const metrics = @import("ymui").metrics;
const cut_label = @import("../content/cut_label.zig");
const tooltip = @import("../overlays/tooltip.zig");

const SettingsRow = @This();
const assert = std.debug.assert;
const Context = context.Context;
const Error = context.Error;
const Id = id_file.Id;
const Key = id_file.Key;
const Source = std.lang.SourceLocation;

/// The glyph of a row's reset, as the reference draws it.
pub const RESET_ICON: command.Icon = .rotate_ccw;
pub const RESET_TIP = "Reset to default";
/// The widest row in logical pixels, the width of the Settings page.
pub const PAGE_WIDTH_MAX: f32 = 720;
const ROW_HEIGHT_MIN: f32 = 36;
/// A row's text keeps this much beside its control, else the control goes under the text.
const TEXT_WIDTH_MIN: f32 = 160;
/// A description that needs more than one line keeps this much: a thinner column wraps it to a
/// tall stack of short lines.
const DESCRIPTION_WIDTH_MIN: f32 = 240;
/// The same two limits in cells.
const TEXT_CELLS_MIN: f32 = 18;
const DESCRIPTION_CELLS_MIN: f32 = 30;
const CUT_BYTES_MAX = 512;
const NESTED_ROWS_MAX = Context.SETTINGS_ROWS_MAX;

options: Options,

const Options = struct {
    key: Key = .none,
    tag: []const u8 = "",
    /// Empty: the controls take the whole row.
    title: []const u8,
    description: []const u8 = "",
    dirty: bool = false,
    control_width: ?f32 = null,
    control_below: bool = false,
    child: bool = false,
    lit: bool = false,
    title_tag: []const u8 = "",
};

pub const Row = struct {
    id: Id,
    /// The reset icon fired in this frame.
    reset: bool,
    /// The control is under the text: it was too wide to leave the text its room.
    stacked: bool,
};

pub fn new(title: []const u8) SettingsRow {
    return .{ .options = .{ .title = title } };
}

pub fn key(row: SettingsRow, value: Key) SettingsRow {
    var next = row;
    next.options.key = value;
    return next;
}

pub fn tag(row: SettingsRow, value: []const u8) SettingsRow {
    var next = row;
    next.options.tag = value;
    return next;
}

/// Small muted text under the title; it wraps.
pub fn description(row: SettingsRow, value: []const u8) SettingsRow {
    var next = row;
    next.options.description = value;
    return next;
}

/// The value is not the default: the reset icon shows.
pub fn dirty(row: SettingsRow, value: bool) SettingsRow {
    var next = row;
    next.options.dirty = value;
    return next;
}

/// The width of the controls when known before their first layout (it decides the stacking).
pub fn control_width(row: SettingsRow, value: ?f32) SettingsRow {
    var next = row;
    next.options.control_width = value;
    return next;
}

/// The controls go under the text at any width.
pub fn control_below(row: SettingsRow, value: bool) SettingsRow {
    var next = row;
    next.options.control_below = value;
    return next;
}

/// A search jumped to this row: the selection fill shows.
pub fn lit(row: SettingsRow, value: bool) SettingsRow {
    var next = row;
    next.options.lit = value;
    return next;
}

/// Dependent row below its parent: text and hairline indent by `Space.xl` (2 cells),
/// and the control keeps the same right edge.
pub fn child(row: SettingsRow, value: bool) SettingsRow {
    var next = row;
    next.options.child = value;
    return next;
}

/// The test tag of the title.
pub fn title_tag(row: SettingsRow, value: []const u8) SettingsRow {
    var next = row;
    next.options.title_tag = value;
    return next;
}

fn row_src() Source {
    return @src();
}

fn control_src() Source {
    return @src();
}

/// Opens the row and its control slot. Declare the controls, then call `end`.
pub fn begin(row: SettingsRow, ctx: *Context, src: Source) Error!Row {
    const options = row.options;
    const m = &ctx.metrics;
    if (ctx.settings_row_depth > 0 and ctx.nested_settings_row_source == null) {
        ctx.nested_settings_row_source = src;
    }
    const outer_id = try ctx.make_id(src, options.key);
    const id = if (options.child) id_file.make(outer_id, row_src(), .none) else outer_id;
    const control = id_file.make(id, control_src(), .none);
    const row_box = ctx.box_of(id);
    const row_width = if (row_box) |box| box.width else m.px(PAGE_WIDTH_MAX, 80);
    const measured = options.control_width orelse
        if (ctx.box_of(control)) |box| box.width else 0;
    assert(std.math.isFinite(measured) and measured >= 0);
    // The choice reads the last layout: a new width needs one more frame to settle. A new
    // window width also needs one: the row's box of the last layout has the old width.
    for ([_]f32{ row_width, measured, m.size.width }, 0..) |width, slot| {
        const last = try ctx.state(f32, id, @intCast(slot), 0);
        if (last.* != width) {
            last.* = width;
            ctx.refresh(@src());
        }
    }
    const control_gap: f32 = if (m.unit == .pixel) m.gap(.xxl) else 2;
    const stack_gap: f32 = if (m.unit == .pixel) m.gap(.md) else 0;
    const text_min = m.px(TEXT_WIDTH_MIN, TEXT_CELLS_MIN);
    const description_min = m.px(DESCRIPTION_WIDTH_MIN, DESCRIPTION_CELLS_MIN);
    const room = control_gap + if (options.description.len > 0) std.math.clamp(
        ctx.text_size(.small, options.description).width,
        text_min,
        description_min,
    ) else text_min;
    const stacked = options.control_below or
        (options.title.len > 0 and measured + room > row_width);
    const gap = if (stacked) stack_gap else control_gap;
    // A whole width for the text beside the control: Levi compresses a grow column that its
    // text overfills only to within its epsilon (0.01), and that fraction moves the control off
    // the cell grid, where a press on its first cell misses it. 0: no limit.
    const text_width: f32 = if (row_box != null and !stacked and measured > 0)
        @max(1, @floor(row_width - measured - gap))
    else
        0;
    const title_span: event.Span = if (options.title.len > 0)
        try ctx.add_text(options.title)
    else
        .empty;
    if (options.child) {
        const indent: u16 = if (m.unit == .pixel) m.space(.xl) else 2;
        try element.box_open_exact(ctx, outer_id, .{
            .width = .grow,
        }, .{ .left = indent });
    }
    errdefer if (options.child) ctx.close();
    if (options.child) {
        const made_row = try ctx.make_id(row_src(), .none);
        assert(made_row == id);
    }
    try element.box_open_exact(ctx, id, .{
        .tag = options.tag,
        .direction = if (stacked) .column else .row,
        .width = .grow,
        .fill = if (options.lit) .selection else .none,
        .border = .thin,
        .border_color = .border,
        .border_sides = .{ .left = false, .right = false, .top = false },
        .height_min = m.px(ROW_HEIGHT_MIN, 1),
    }, .{
        .top = if (m.unit == .pixel) m.space(.row_gap) else 0,
        .bottom = m.space(.row_gap),
        .gap = @intFromFloat(gap),
    });
    errdefer ctx.close();
    const reset = if (options.title.len > 0)
        try text(ctx, options, row_box != null, row_width, text_width)
    else
        false;
    const made = try ctx.make_id(control_src(), .none);
    assert(made == control);
    try element.box_open(ctx, made, .{
        .width = if (options.title.len == 0) .grow else .fit,
        .align_y = .center,
        .height_min = m.control_height(.medium),
        .gap = .md,
    });
    if (ctx.settings_row_depth < NESTED_ROWS_MAX) {
        ctx.settings_row_titles[ctx.settings_row_depth] = title_span;
        const bit: u16 = @as(u16, 1) << @intCast(ctx.settings_row_depth);
        if (options.child) {
            ctx.settings_row_child_mask |= bit;
        } else {
            ctx.settings_row_child_mask &= ~bit;
        }
    }
    if (ctx.settings_row_depth < std.math.maxInt(u8)) ctx.settings_row_depth += 1;
    return .{ .id = id, .reset = reset, .stacked = stacked };
}

/// Closes the control slot and the row.
pub fn end(ctx: *Context) void {
    ctx.close();
    ctx.close();
    if (ctx.settings_row_depth > 0) {
        ctx.settings_row_depth -= 1;
        if (ctx.settings_row_depth < NESTED_ROWS_MAX) {
            ctx.settings_row_titles[ctx.settings_row_depth] = .empty;
            const bit: u16 = @as(u16, 1) << @intCast(ctx.settings_row_depth);
            if ((ctx.settings_row_child_mask & bit) != 0) {
                ctx.settings_row_child_mask &= ~bit;
                ctx.close();
            }
        }
    }
}

/// The title line (with the reset icon) and the description. True: the reset fired.
fn text(
    ctx: *Context,
    options: Options,
    laid_out: bool,
    row_width: f32,
    text_width: f32,
) Error!bool {
    const m = &ctx.metrics;
    const cut = m.unit == .pixel and laid_out;
    const text_id = try ctx.make_id(@src(), .none);
    try element.box_open(ctx, text_id, .{
        .direction = .column,
        .width = .grow,
        .width_max = text_width,
        .gap = .tab_gap,
    });
    defer ctx.close();
    const line_id = try ctx.make_id(@src(), .none);
    try element.box_open(ctx, line_id, .{
        .width = .grow,
        .align_y = .center,
        .height_min = m.control_height(.medium),
        .gap = .toolbar_pad,
    });
    var title_buf: [CUT_BYTES_MAX]u8 = undefined;
    const shown_title: WordCut = if (cut)
        word_cut(ctx, .ui, options.title, row_width / 2, &title_buf)
    else
        .{ .text = options.title, .cut = false };
    const title_id = try element.label(ctx, @src(), shown_title.text, .{
        .tag = options.title_tag,
    });
    if (shown_title.cut) try tooltip.Tooltip.new(title_id)
        .text(options.title)
        .side(.below)
        .show(ctx);
    const reset = if (options.dirty) try reset_button(ctx) else false;
    ctx.close();
    if (options.description.len > 0) {
        var description_buf: [CUT_BYTES_MAX]u8 = undefined;
        const room = if (text_width > 0) text_width else row_width;
        const description_room = @max(room, m.px(TEXT_WIDTH_MIN, 20));
        const shown: WordCut = if (cut)
            word_cut(ctx, .small, options.description, description_room, &description_buf)
        else
            .{ .text = options.description, .cut = false };
        _ = try element.label(ctx, @src(), shown.text, .{ .role = .small, .color = .muted });
    }
    return reset;
}

/// The reset icon of a row: a muted glyph, a fill on hover, a tab stop before the control.
fn reset_button(ctx: *Context) Error!bool {
    const id = try ctx.make_id(@src(), .none);
    const hit = try element.interact(ctx, @src(), id, .{});
    const side: f32 = if (ctx.metrics.unit == .pixel) ctx.metrics.line else 2;
    try element.box_open(ctx, id, .{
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
    try tooltip.Tooltip.new(id).text(RESET_TIP).side(.below).show(ctx);
    _ = try element.label(ctx, @src(), RESET_ICON.glyph(), .{
        .icon = RESET_ICON,
        .icon_size = .small,
        .color = if (hit.hovered) .strong else .muted,
        .wrap = .none,
    });
    element.box_end(ctx);
    return hit.fired();
}

pub const WordCut = cut_label.Cut;

/// Shorten one unbreakable word (no spaces) wider than `room`.
/// Paths keep their end (with leading "…"); other text keeps its start (with trailing "…").
/// Cuts only on UTF-8 codepoint boundaries (reference: src/gui/app_settings.odin:108).
pub fn word_cut(
    ctx: *const Context,
    role: metrics.TextRole,
    value: []const u8,
    room: f32,
    buf: []u8,
) WordCut {
    if (value.len == 0 or room <= 0) return .{ .text = value, .cut = false };
    if (std.mem.findScalar(u8, value, ' ') != null) return .{ .text = value, .cut = false };
    if (ctx.text_size(role, value).width <= room) return .{ .text = value, .cut = false };
    const ellipsis = "…";
    const left = room - ctx.text_size(role, ellipsis).width;
    if (left <= 0 or buf.len < ellipsis.len) return .{ .text = value, .cut = false };
    if (std.mem.findScalar(u8, value, '/') != null) {
        var k: usize = value.len;
        while (k > 0 and ctx.text_size(role, value[k - 1 ..]).width <= left) {
            k -= 1;
        }
        // Advance to the next UTF-8 codepoint start.
        while (k < value.len and (value[k] & 0xc0) == 0x80) {
            k += 1;
        }
        const tail = value[k..];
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
    return cut_label.cut_end(ctx, role, value, room, buf);
}
