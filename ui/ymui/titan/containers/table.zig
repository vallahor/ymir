//! Immediate-mode table. Draw only body rows from `first` up to `end`.
const Table = @This();
const std = @import("std");
const context = @import("ymui").context;
const element = @import("ymui").element;
const ColorToken = @import("ymui").command.ColorToken;
const StyleId = @import("ymui").style.StyleId;
const id_file = @import("ymui").id;
const metrics = @import("ymui").metrics;
const scroll = @import("ymui").scroll;
const assert = std.debug.assert;
const Context = context.Context;
const Error = context.Error;
const Id = id_file.Id;
const SourceLocation = std.lang.SourceLocation;

pub const COLUMNS_MAX = 64;
pub const ROWS_VISIBLE_MAX = 24;
const TEXT_BYTES_MAX = 1024;
const ELLIPSIS = "…";
const PADDING: metrics.Space = .sm;

pub const Alignment = enum { left, right, center };
pub const Column = struct {
    heading: []const u8 = "",
    /// Fixed sizes are in the frame unit. Percent is a fraction of the table's inner width.
    width: element.Sizing = .grow,
    alignment: Alignment = .left,
};
pub const Variant = enum { bordered, borderless };
pub const Options = struct {
    key: id_file.Key = .none,
    tag: []const u8 = "",
    disabled: bool = false,
    tab_index: u16 = 0,
    /// Null fills the parent. A fixed width includes the outer border.
    width: ?f32 = null,
    row_height: ?f32 = null,
    visible_rows: u16 = 8,
    head: bool = true,
    caption: []const u8 = "",
    variant: Variant = .bordered,
    zebra: bool = true,
    selectable: bool = false,
    selected: ?u32 = null,
};
pub const Row = union(enum) { body: u32, footer };
pub const RowOptions = struct { tag: []const u8 = "" };
pub const CellOptions = struct {
    tag: []const u8 = "",
    text_tag: []const u8 = "",
    selected: bool = false,
};

// Context state stores small values. Use one slot per group of fit widths.
const FitWidths = [@import("ymui").state.value_bytes_max / @sizeOf(f32)]f32;
comptime {
    assert(COLUMNS_MAX % @typeInfo(FitWidths).array.len == 0);
}
const Section = enum { head, body, footer };
const OpenRow = struct {
    color: ColorToken,
    role: metrics.TextRole,
    next_column: u8 = 0,
};

/// The visible body range, excluding the head and footer. These are indices into the model.
first: u32 = 0,
end: u32 = 0,
id: Id,
columns: []const Column,
options: Options,
inner_width: f32,
row_height: f32,
widths: [COLUMNS_MAX]f32,
measured: [COLUMNS_MAX]f32 = @splat(0),
body_open: bool = false,
virtual: bool = false,
footer_drawn: bool = false,
last_row: ?u32 = null,
open_row: ?OpenRow = null,

/// Opens the table, draws its head if present and opens the body viewport.
/// Keep `columns` valid through `table_end`. Fit widths measure the submitted rows.
pub fn table_begin(
    ctx: *Context,
    src: SourceLocation,
    columns: []const Column,
    row_count: u32,
    options: Options,
) Error!Table {
    assert(columns.len > 0);
    assert(columns.len <= COLUMNS_MAX);
    assert(options.visible_rows > 0);
    assert(options.visible_rows <= ROWS_VISIBLE_MAX);
    if (options.selected) |selected| assert(selected < row_count);
    const id = try ctx.make_id(src, options.key);
    const measured = try read_fit_widths(ctx, id, columns.len);
    const border: metrics.BorderKind = if (options.variant == .bordered) .hairline else .none;
    const edges: f32 = 2 * @as(f32, @floatFromInt(ctx.metrics.border(border)));
    const box = ctx.box_of(id);
    const width = options.width orelse if (box) |known| known.width else ctx.metrics.size.width;
    const has_vbar = ctx.metrics.unit == .pixel and
        row_count > options.visible_rows and !options.disabled;
    const vbar_gutter: f32 = if (has_vbar) scroll.VerticalBar.gutter_width(ctx) else 0;
    const inner_width = @max(0, width - edges - vbar_gutter);
    const row_height = options.row_height orelse ctx.metrics.control_height(.default);
    assert(std.math.isFinite(width) and width >= 0);
    assert(std.math.isFinite(row_height) and row_height > 0);
    var table: Table = .{
        .id = id,
        .columns = columns,
        .options = options,
        .inner_width = inner_width,
        .row_height = row_height,
        .widths = column_widths(ctx.metrics.unit, columns, inner_width, &measured),
    };
    try element.box_open(ctx, id, .{
        .tag = options.tag,
        .semantic = .table,
        .direction = .column,
        .width = if (options.width) |fixed| .{ .fixed = fixed } else .grow,
        .border = border,
        .clip_x = true,
    });
    errdefer ctx.close();
    if (options.head) try draw_head(ctx, &table);
    try open_body(ctx, &table, row_count);
    return table;
}

fn draw_head(ctx: *Context, table: *Table) Error!void {
    _ = try open_row_box(ctx, table, .head, 0, .{});
    errdefer ctx.close();
    for (table.columns) |column| try table.cell(ctx, column.heading, .{});
    table.row_end(ctx);
}

fn open_body(ctx: *Context, table: *Table, row_count: u32) Error!void {
    const visible = table.options.visible_rows;
    if (row_count > visible and !table.options.disabled) {
        const window = try scroll.scroll_list_begin(ctx, @src(), row_count, .{
            .rows = visible,
            .row_height = table.row_height,
            .reveal = table.options.selected,
        });
        table.first = window.first;
        table.end = window.end;
        table.virtual = true;
    } else {
        _ = try element.box_begin(ctx, @src(), .{ .width = .grow, .direction = .column });
        table.end = @min(row_count, visible);
    }
    table.body_open = true;
}

fn close_body(ctx: *Context, table: *Table) void {
    if (!table.body_open) return;
    if (table.virtual) scroll.scroll_list_end(ctx) else ctx.close();
    table.body_open = false;
}

/// Opens a body row or the optional footer. Body indices must increase within the visible range.
/// Returns true when a selectable row is clicked or activated by the keyboard.
pub fn row(table: *Table, ctx: *Context, which: Row, options: RowOptions) Error!bool {
    assert(table.open_row == null);
    return switch (which) {
        .body => |index| blk: {
            assert(table.body_open);
            assert(index >= table.first and index < table.end);
            if (table.last_row) |previous| assert(index > previous);
            const fired = try open_row_box(ctx, table, .body, index, options);
            table.last_row = index;
            break :blk fired;
        },
        .footer => blk: {
            assert(!table.footer_drawn);
            close_body(ctx, table);
            _ = try open_row_box(ctx, table, .footer, 0, options);
            table.footer_drawn = true;
            break :blk false;
        },
    };
}

fn open_row_box(
    ctx: *Context,
    table: *Table,
    section: Section,
    index: u32,
    options: RowOptions,
) Error!bool {
    const key = (@as(u64, index) << 2) | @backingInt(section);
    const id = try ctx.make_id(@src(), .{ .number = key });
    const is_body = section == .body;
    var interaction: element.Interaction = .{ .id = id };
    if (is_body and !table.options.disabled) {
        if (table.options.selectable) {
            interaction = try element.interact(ctx, @src(), id, .{
                .tab_index = table.options.tab_index,
            });
        } else if (ctx.target_of(id)) |target| {
            // A read-only row can highlight but must not take the keyboard focus.
            interaction.hovered = ctx.hovered(target);
        }
    }
    const fired = interaction.fired();
    const selected = is_body and (table.options.selected == index or fired);
    const states = interaction.states(selected, table.options.disabled);
    const style: StyleId = if (is_body) .table_row else .table_header;
    var resolved = element.resolve(ctx, style, .none, states);
    if (table.options.zebra and is_body and index % 2 == 1 and resolved.look.fill == .none) {
        resolved.look.fill = .surface;
    }
    resolved.border = if (states.focus and ctx.metrics.unit == .pixel) .focus else .none;
    try element.styled_open(ctx, id, resolved, .{
        .tag = options.tag,
        .semantic = .row,
        .width = .grow,
        .height = .{ .fixed = table.row_height },
        .overlay_border = true,
        .reserve_border = false,
    });
    table.open_row = .{ .color = resolved.text(), .role = if (is_body) .ui else .bold };
    return fired;
}

/// Draw the next cell in the open row. Text is single-line and clipped at a UTF-8 boundary.
pub fn cell(table: *Table, ctx: *Context, text: []const u8, options: CellOptions) Error!void {
    const current = &table.open_row.?;
    const index = current.next_column;
    assert(index < table.columns.len);
    const column = table.columns[index];
    const width = table.widths[index];
    var line: Line = .init(text);
    const natural = ctx.text_size(current.role, line.bytes[0..line.len]).width;
    const padding = ctx.metrics.gap(PADDING);
    if (column.width == .fit) {
        table.measured[index] = @max(table.measured[index], natural + 2 * padding);
    }
    const inset: metrics.Space = if (width > 2 * padding) PADDING else .none;
    const color = if (options.selected)
        element.resolve(ctx, .table_row, .none, .{ .on = true }).text()
    else
        current.color;
    try paint_cell(ctx, .{
        .width = width,
        .inset = inset,
        .alignment = column.alignment,
        .role = current.role,
        .color = color,
    }, &line, natural, index, options);
    current.next_column += 1;
}

const CellLook = struct {
    width: f32,
    inset: metrics.Space,
    alignment: Alignment,
    role: metrics.TextRole,
    color: ColorToken,
};

fn paint_cell(
    ctx: *Context,
    look: CellLook,
    line: *Line,
    natural: f32,
    index: u8,
    options: CellOptions,
) Error!void {
    _ = try element.box_begin(ctx, @src(), .{
        .key = .{ .number = index },
        .tag = options.tag,
        .semantic = .cell,
        .states = .{ .on = options.selected },
        .fill = if (options.selected) .selection else .none,
        .width = .{ .fixed = look.width },
        .height = .grow,
        .padding_x = look.inset,
        // The measured label fits this cell. Reserve clip boxes for the table and its viewport.
        .align_x = switch (look.alignment) {
            .left => .start,
            .right => .end,
            .center => .center,
        },
        .align_y = .center,
    });
    defer ctx.close();
    const limit = look.width - 2 * ctx.metrics.gap(look.inset);
    const label = line.clip(ctx, look.role, natural, limit);
    if (label.len > 0) _ = try element.label(ctx, @src(), label, .{
        .tag = options.text_tag,
        .role = look.role,
        .color = look.color,
        .wrap = .none,
    });
}

pub fn row_end(table: *Table, ctx: *Context) void {
    assert(table.open_row.?.next_column == table.columns.len);
    table.open_row = null;
    ctx.close();
}

/// Closes the table and draws its caption after the body and optional footer.
pub fn table_end(table: *Table, ctx: *Context) Error!void {
    assert(table.open_row == null);
    close_body(ctx, table);
    defer ctx.close();
    if (table.options.caption.len > 0) {
        var line: Line = .init(table.options.caption);
        const role: metrics.TextRole = .small;
        const natural = ctx.text_size(role, line.bytes[0..line.len]).width;
        const label = line.clip(ctx, role, natural, table.inner_width);
        _ = try element.label(ctx, @src(), label, .{
            .role = role,
            .color = .muted,
            .wrap = .none,
        });
    }
    const last_width = try ctx.state(f32, table.id, 0, -1);
    var changed = last_width.* != table.inner_width;
    last_width.* = table.inner_width;
    const groups = @divCeil(table.columns.len, @typeInfo(FitWidths).array.len);
    for (0..groups) |index| {
        const old = try ctx.state(FitWidths, table.id, @intCast(index + 1), @splat(0));
        const new = table.measured[index * old.len ..][0..old.len];
        if (!std.mem.eql(f32, old, new)) {
            old.* = new.*;
            changed = true;
        }
    }
    // The next frame uses the actual parent width and a shared fit width for each column.
    if (changed) ctx.refresh(@src());
}

fn read_fit_widths(ctx: *Context, id: Id, count: usize) Error![COLUMNS_MAX]f32 {
    assert(count <= COLUMNS_MAX);
    var measured: [COLUMNS_MAX]f32 = @splat(0);
    const groups = @divCeil(count, @typeInfo(FitWidths).array.len);
    for (0..groups) |index| {
        const widths = try ctx.state(FitWidths, id, @intCast(index + 1), @splat(0));
        @memcpy(measured[index * widths.len ..][0..widths.len], widths);
    }
    return measured;
}

fn column_widths(
    unit: metrics.Unit,
    columns: []const Column,
    space: f32,
    measured: *const [COLUMNS_MAX]f32,
) [COLUMNS_MAX]f32 {
    var widths: [COLUMNS_MAX]f32 = @splat(0);
    var reserved: f32 = 0;
    var intrinsic: f32 = 0;
    var growing: u8 = 0;
    for (columns, widths[0..columns.len], measured[0..columns.len]) |column, *width, natural| {
        switch (column.width) {
            .fixed => |value| {
                assert(std.math.isFinite(value) and value >= 0);
                width.* = value;
            },
            .percent => |fraction| {
                assert(fraction >= 0 and fraction <= 1);
                width.* = fraction * space;
            },
            .fit => intrinsic += natural,
            .grow => growing += 1,
        }
        if (unit == .cell) width.* = @floor(width.*);
        reserved += width.*;
    }
    var remaining = @max(0, space - reserved);
    const fit_scale = if (intrinsic > remaining) remaining / intrinsic else 1;
    for (columns, widths[0..columns.len], measured[0..columns.len]) |column, *width, natural| {
        if (column.width != .fit) continue;
        const size = natural * fit_scale;
        width.* = if (unit == .cell) @floor(size) else size;
        remaining = @max(0, remaining - width.*);
    }
    for (columns, widths[0..columns.len]) |column, *width| {
        if (column.width != .grow) continue;
        const size = remaining / @as(f32, @floatFromInt(growing));
        width.* = if (unit == .cell) @floor(size) else size;
        growing -= 1;
        remaining = @max(0, remaining - width.*);
    }
    return widths;
}

const Line = struct {
    bytes: [TEXT_BYTES_MAX + ELLIPSIS.len]u8 = undefined,
    /// Byte index after each complete code point; clip can bisect without splitting UTF-8.
    boundaries: [TEXT_BYTES_MAX + 1]u16 = undefined,
    count: u16 = 0,
    len: u16 = 0,
    truncated: bool = false,

    fn init(text: []const u8) Line {
        var line: Line = .{};
        line.boundaries[0] = 0;
        const limit = @min(text.len, TEXT_BYTES_MAX);
        var index: usize = 0;
        while (index < limit) {
            const byte = text[index];
            const length = std.unicode.utf8ByteSequenceLength(byte) catch 1;
            if (index + length > limit) break;
            const sequence = text[index..][0..length];
            const codepoint = std.unicode.utf8Decode(sequence) catch '?';
            if (codepoint < 0x20 or codepoint == 0x7f) {
                line.bytes[line.len] = ' ';
                line.len += 1;
            } else if (codepoint == '?' and byte != '?') {
                line.bytes[line.len] = '?';
                line.len += 1;
            } else {
                @memcpy(line.bytes[line.len..][0..length], sequence);
                line.len += length;
            }
            index += length;
            line.count += 1;
            line.boundaries[line.count] = line.len;
        }
        line.truncated = index != text.len;
        return line;
    }

    fn clip(
        line: *Line,
        ctx: *Context,
        role: metrics.TextRole,
        natural: f32,
        limit: f32,
    ) []const u8 {
        if (!line.truncated and natural <= limit) return line.bytes[0..line.len];
        if (ctx.text_size(role, ELLIPSIS).width > limit) return "";
        var low: u16 = 0;
        var high: u16 = line.count;
        while (low < high) {
            const mid = low + @divFloor(high - low + 1, 2);
            const end = line.boundaries[mid];
            const tail = line.bytes[end..][0..ELLIPSIS.len];
            // Save only initialized bytes. The marker can reach beyond the original text.
            const known = @min(tail.len, line.len - end);
            var saved: [ELLIPSIS.len]u8 = undefined;
            @memcpy(saved[0..known], tail[0..known]);
            @memcpy(tail, ELLIPSIS);
            const width = ctx.text_size(role, line.bytes[0 .. end + ELLIPSIS.len]).width;
            @memcpy(tail[0..known], saved[0..known]);
            if (width <= limit) low = mid else high = mid - 1;
        }
        const end = line.boundaries[low];
        @memcpy(line.bytes[end..][0..ELLIPSIS.len], ELLIPSIS);
        return line.bytes[0 .. end + ELLIPSIS.len];
    }
};
