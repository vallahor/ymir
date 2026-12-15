//! GFM Markdown table layout and box-drawing renderer for the TUI screen.
//! Renders aligned box-drawing grids with proportional water-filling column shrink,
//! word wrapping, CJK/wide-char width accounting, and stacked card fallback on ultra-narrow
//! viewports.

const std = @import("std");
const client_file = @import("ymir_client");
const markdown = client_file.markdown;
const cells = @import("cells.zig");
const theme = @import("theme.zig");
const Screen = @import("screen.zig");

const Allocator = std.mem.Allocator;
const Style = cells.Style;
const TableAlign = markdown.TableAlign;
const assert = std.debug.assert;

pub const TABLE_ROWS_MAX: usize = 256;
const LEFT_MARGIN: u16 = 2;
const MIN_COL_WIDTH: u16 = 4;

const CellSpan = struct {
    text_start: u32,
    text_len: u32,
    link_start: u32,
    link_len: u32,
    width: u16,
};

const WrapSlice = struct {
    start: u32,
    end: u32,
    width: u16,
};

const StyledPool = struct {
    bytes: std.ArrayList(u8) = .empty,
    styles: std.ArrayList(Style) = .empty,
    links: std.ArrayList(Screen.LinkSpan) = .empty,

    fn deinit(pool: *StyledPool, gpa: Allocator) void {
        pool.bytes.deinit(gpa);
        pool.styles.deinit(gpa);
        pool.links.deinit(gpa);
    }

    fn styled_text(pool: *const StyledPool, span: CellSpan, plain: Style) Screen.StyledText {
        return .{
            .bytes = pool.bytes.items[span.text_start..][0..span.text_len],
            .plain = plain,
            .styles = pool.styles.items[span.text_start..][0..span.text_len],
            .links = pool.links.items[span.link_start..][0..span.link_len],
            .base_offset = 0,
        };
    }
};

/// Solves column widths for `natural` widths inside `avail_w` (excluding left margin).
/// Returns `true` when the table fits as a box-drawing grid (populating `out[0..cols]`),
/// or `false` when the viewport is too narrow (`inner_w < cols * 4`) and requires stacked
/// card-per-row fallback.
pub fn solve_column_widths(natural: []const u16, avail_w: u16, out: []u16) bool {
    const cols = natural.len;
    assert(cols > 0 and cols <= markdown.TABLE_COLUMNS_MAX);
    assert(out.len >= cols);

    const overhead: u16 = @intCast(3 * cols + 1);
    if (avail_w < overhead) return false;
    const inner_w: u16 = avail_w - overhead;

    var sum_natural: u32 = 0;
    for (natural) |w| sum_natural += w;
    if (sum_natural <= inner_w) {
        @memcpy(out[0..cols], natural);
        return true;
    }
    if (inner_w < cols * MIN_COL_WIDTH) return false;

    var locked: [markdown.TABLE_COLUMNS_MAX]bool = @splat(false);
    var remaining_budget: u32 = inner_w;
    var remaining_cols: usize = cols;

    // Water-filling pass 1: keep narrow columns at their natural width.
    for (0..cols) |_| {
        if (remaining_cols == 0) break;
        const fair: u32 = remaining_budget / @as(u32, @intCast(remaining_cols));
        var locked_any = false;
        for (natural, 0..) |nat, c| {
            if (!locked[c] and nat <= fair) {
                out[c] = nat;
                locked[c] = true;
                remaining_budget -= nat;
                remaining_cols -= 1;
                locked_any = true;
            }
        }
        if (!locked_any) break;
    }

    // Water-filling pass 2: proportional split across remaining wide columns with min 4 cols.
    for (0..cols) |_| {
        if (remaining_cols == 0) break;
        var sum_unlocked: u64 = 0;
        for (natural, 0..) |nat, c| {
            if (!locked[c]) sum_unlocked += nat;
        }
        if (sum_unlocked == 0) break;

        var clamped_any = false;
        const iter_budget: u64 = remaining_budget;
        for (natural, 0..) |nat, c| {
            if (locked[c]) continue;
            const share: u64 = (iter_budget * @as(u64, nat)) / sum_unlocked;
            if (share < MIN_COL_WIDTH) {
                out[c] = MIN_COL_WIDTH;
                locked[c] = true;
                remaining_budget -= MIN_COL_WIDTH;
                remaining_cols -= 1;
                clamped_any = true;
            }
        }
        if (clamped_any) continue;

        var assigned: u32 = 0;
        for (natural, 0..) |nat, c| {
            if (locked[c]) continue;
            const numer: u64 = @as(u64, remaining_budget) * @as(u64, nat);
            const share: u16 = @intCast(numer / sum_unlocked);
            out[c] = @max(MIN_COL_WIDTH, @min(nat, share));
            assigned += out[c];
        }

        // Distribute integer-division remainder to the unlocked columns with largest deficit.
        var leftover: u32 = remaining_budget -| assigned;
        while (leftover > 0) {
            var best_col: ?usize = null;
            var best_deficit: u16 = 0;
            for (natural, 0..) |nat, c| {
                if (locked[c] or out[c] >= nat) continue;
                const deficit = nat - out[c];
                if (best_col == null or deficit > best_deficit) {
                    best_col = c;
                    best_deficit = deficit;
                }
            }
            const pick = best_col orelse break;
            out[pick] += 1;
            leftover -= 1;
        }
        break;
    }

    return true;
}

/// Renders a GFM Markdown table starting at `head_line`, consuming all consecutive `.table_body`
/// lines from `content` while leaving the following non-table line unread.
pub fn draw(
    lines: *Screen.Lines,
    content: *markdown.Lines,
    head_line: markdown.Line,
    prose_style: Style,
) Screen.UsageError!void {
    const head_bytes = content.bytes(head_line);
    const head_cells = markdown.table_cells(head_bytes);
    const cols: usize = head_cells.count;
    if (cols == 0) return;
    const aligns: [markdown.TABLE_COLUMNS_MAX]TableAlign = content.table_aligns;

    var body_lines: [TABLE_ROWS_MAX]markdown.Line = undefined;
    var body_count: usize = 0;
    var overflow_rows: usize = 0;
    while (true) {
        const saved = content.*;
        const next_line = content.next() orelse break;
        if (next_line.kind != .table_body) {
            content.* = saved;
            break;
        }
        if (body_count < TABLE_ROWS_MAX) {
            body_lines[body_count] = next_line;
            body_count += 1;
        } else {
            overflow_rows += 1;
        }
    }

    if (lines.width == 0) return;

    const gpa = lines.output.allocator;
    var pool: StyledPool = .{};
    defer pool.deinit(gpa);

    const total_rows: usize = 1 + body_count;
    var spans: std.ArrayList(CellSpan) = .empty;
    defer spans.deinit(gpa);
    try spans.ensureTotalCapacity(gpa, total_rows * cols);

    const head_bg = lines.palette.surface;
    const head_style: Style = .{
        .fg = lines.palette.strong,
        .bg = head_bg,
        .mods = .{ .bold = true },
    };

    var natural: [markdown.TABLE_COLUMNS_MAX]u16 = @splat(1);
    for (0..cols) |c| {
        const span = try style_cell(
            gpa,
            lines.palette,
            lines.method,
            head_cells.values[c],
            head_style,
            &pool,
        );
        spans.appendAssumeCapacity(span);
        natural[c] = @max(natural[c], span.width);
    }

    for (body_lines[0..body_count]) |body_line| {
        const row_cells = markdown.table_cells_for(content.bytes(body_line), @intCast(cols));
        for (0..cols) |c| {
            const span = try style_cell(
                gpa,
                lines.palette,
                lines.method,
                row_cells.values[c],
                prose_style,
                &pool,
            );
            spans.appendAssumeCapacity(span);
            natural[c] = @max(natural[c], span.width);
        }
    }

    if (last_line_has_content(lines)) try lines.newline();

    const margin: u16 = if (lines.width > LEFT_MARGIN) LEFT_MARGIN else 0;
    const avail_w: u16 = lines.width -| margin;

    var col_widths: [markdown.TABLE_COLUMNS_MAX]u16 = @splat(0);
    if (solve_column_widths(natural[0..cols], avail_w, col_widths[0..cols])) {
        try draw_grid(
            lines,
            &pool,
            spans.items,
            cols,
            body_count,
            aligns[0..cols],
            col_widths[0..cols],
            margin,
            head_style,
            prose_style,
        );
    } else {
        try draw_stacked(
            lines,
            &pool,
            spans.items,
            cols,
            body_count,
            margin,
            avail_w,
            prose_style,
        );
    }

    if (overflow_rows > 0) {
        var foot_buf: [48]u8 = undefined;
        const foot = std.mem.print(
            &foot_buf,
            "… (+{d} more rows)",
            .{overflow_rows},
        ) catch "… (+more rows)";
        const foot_style: Style = .{ .fg = lines.palette.muted, .mods = .{ .dim = true } };
        if (margin > 0) try lines.put_spaces(margin, .{});
        try lines.put(foot, foot_style, false);
        try lines.newline();
    }

    // Emit 1 blank row below, consuming a single immediately following blank markdown line
    // so `table\n\nNext` and `table\nNext` both render with one blank row below.
    try lines.newline();
    const saved_after = content.*;
    if (content.next()) |after_line| {
        const trimmed = std.mem.trim(u8, content.bytes(after_line), " \t\r");
        if (after_line.kind != .text or trimmed.len > 0) {
            content.* = saved_after;
        }
    }
}

fn last_line_has_content(lines: *const Screen.Lines) bool {
    if (lines.lines.items.len == 0) return false;
    const last_idx = lines.lines.items.len - 1;
    const start = if (last_idx > 0) lines.lines.items[last_idx - 1].cells_end else 0;
    return lines.lines.items[last_idx].cells_end > start;
}

fn style_cell(
    gpa: Allocator,
    palette: theme.Palette,
    method: cells.WidthMethod,
    raw: []const u8,
    plain: Style,
    pool: *StyledPool,
) !CellSpan {
    const text_start: u32 = @intCast(pool.bytes.items.len);
    const link_start: u32 = @intCast(pool.links.items.len);
    var parts = markdown.Inline.init(raw);
    for (0..raw.len) |_| {
        const part = parts.next() orelse break;
        const style: Style = switch (part.kind) {
            .bold => .{ .fg = palette.strong, .bg = plain.bg, .mods = .{ .bold = true } },
            .italic => .{
                .fg = plain.fg,
                .bg = plain.bg,
                .mods = .{ .bold = plain.mods.bold, .italic = true },
            },
            .strike => .{
                .fg = palette.muted,
                .bg = plain.bg,
                .mods = .{ .bold = plain.mods.bold, .strike = true },
            },
            .code, .path => .{
                .fg = palette.inline_code,
                .bg = plain.bg,
                .mods = .{ .bold = plain.mods.bold },
            },
            .link => .{
                .fg = palette.accent,
                .bg = plain.bg,
                .mods = .{ .bold = plain.mods.bold, .underline = .single },
            },
            .text => plain,
        };
        const span_bytes = parts.bytes(part);
        const rel_start: u32 = @intCast(pool.bytes.items.len - text_start);
        var pieces: markdown.UnescapedPipeSlices = .{ .text = span_bytes };
        while (pieces.next()) |piece| {
            try pool.bytes.appendSlice(gpa, piece);
            try pool.styles.appendNTimes(gpa, style, piece.len);
        }
        if (part.kind == .link) {
            const url = parts.url(part);
            if (url.len > 0) {
                try pool.links.append(gpa, .{
                    .start = rel_start,
                    .end = @intCast(pool.bytes.items.len - text_start),
                    .url = url,
                });
            }
        }
    }
    const cell_bytes = pool.bytes.items[text_start..];
    const width_u32 = cells.display_width(cell_bytes, method);
    return .{
        .text_start = text_start,
        .text_len = @intCast(cell_bytes.len),
        .link_start = link_start,
        .link_len = @intCast(pool.links.items.len - link_start),
        .width = @intCast(@min(width_u32, std.math.maxInt(u16))),
    };
}

fn draw_grid(
    lines: *Screen.Lines,
    pool: *const StyledPool,
    spans: []const CellSpan,
    cols: usize,
    body_count: usize,
    aligns: []const TableAlign,
    widths: []const u16,
    margin: u16,
    head_style: Style,
    prose_style: Style,
) !void {
    const gpa = lines.output.allocator;
    const border_style: Style = .{ .fg = lines.palette.border };
    const head_sep_style: Style = .{ .fg = lines.palette.border, .bg = head_style.bg };

    var wrap_buf: std.ArrayList(WrapSlice) = .empty;
    defer wrap_buf.deinit(gpa);

    try draw_hrule(lines, margin, widths, "┌", "┬", "┐", border_style);

    try draw_grid_row(
        lines,
        pool,
        spans[0..cols],
        aligns,
        widths,
        margin,
        head_style,
        border_style,
        head_sep_style,
        &wrap_buf,
    );

    if (body_count > 0) {
        try draw_hrule(lines, margin, widths, "├", "┼", "┤", border_style);
    }

    var prev_height: usize = 1;
    for (0..body_count) |r| {
        const row_spans = spans[(r + 1) * cols ..][0..cols];
        const row_height = try measure_row_height(
            gpa,
            pool,
            row_spans,
            widths,
            lines.method,
            &wrap_buf,
        );
        if (r > 0 and (prev_height > 1 or row_height > 1)) {
            try draw_hrule(lines, margin, widths, "├", "┼", "┤", border_style);
        }
        try draw_grid_row(
            lines,
            pool,
            row_spans,
            aligns,
            widths,
            margin,
            prose_style,
            border_style,
            border_style,
            &wrap_buf,
        );
        prev_height = row_height;
    }

    try draw_hrule(lines, margin, widths, "└", "┴", "┘", border_style);
}

fn measure_row_height(
    gpa: Allocator,
    pool: *const StyledPool,
    row_spans: []const CellSpan,
    widths: []const u16,
    method: cells.WidthMethod,
    scratch: *std.ArrayList(WrapSlice),
) !usize {
    var height: usize = 1;
    for (row_spans, 0..) |span, c| {
        if (span.width <= widths[c]) continue;
        scratch.clearRetainingCapacity();
        const bytes = pool.bytes.items[span.text_start..][0..span.text_len];
        try wrap_cell_slices(gpa, bytes, widths[c], method, scratch);
        height = @max(height, scratch.items.len);
    }
    return height;
}

fn draw_grid_row(
    lines: *Screen.Lines,
    pool: *const StyledPool,
    row_spans: []const CellSpan,
    aligns: []const TableAlign,
    widths: []const u16,
    margin: u16,
    row_style: Style,
    outer_border: Style,
    inner_border: Style,
    wrap_buf: *std.ArrayList(WrapSlice),
) !void {
    const gpa = lines.output.allocator;
    const cols = row_spans.len;
    const pad_style: Style = .{ .bg = row_style.bg };

    wrap_buf.clearRetainingCapacity();
    var slice_starts: [markdown.TABLE_COLUMNS_MAX]usize = undefined;
    var slice_counts: [markdown.TABLE_COLUMNS_MAX]usize = undefined;
    var row_height: usize = 1;

    for (row_spans, 0..) |span, c| {
        slice_starts[c] = wrap_buf.items.len;
        const bytes = pool.bytes.items[span.text_start..][0..span.text_len];
        try wrap_cell_slices(gpa, bytes, widths[c], lines.method, wrap_buf);
        const count = wrap_buf.items.len - slice_starts[c];
        slice_counts[c] = count;
        row_height = @max(row_height, count);
    }

    for (0..row_height) |vl| {
        if (margin > 0) try lines.put_spaces(margin, .{});
        try lines.put("│", outer_border, false);
        for (0..cols) |c| {
            if (c > 0) try lines.put("│", inner_border, false);
            try lines.put_spaces(1, pad_style);
            const col_w = widths[c];
            if (vl < slice_counts[c]) {
                const slice = wrap_buf.items[slice_starts[c] + vl];
                const slack: u16 = col_w -| slice.width;
                const pad_left: u16 = switch (aligns[c]) {
                    .left => 0,
                    .right => slack,
                    .center => slack / 2,
                };
                if (pad_left > 0) try lines.put_spaces(pad_left, pad_style);
                const cell_styled = pool.styled_text(row_spans[c], row_style);
                const written = try put_cell_slice(
                    lines,
                    cell_styled.slice(slice.start, slice.end),
                    col_w -| pad_left,
                );
                const pad_right: u16 = col_w -| pad_left -| written;
                if (pad_right > 0) try lines.put_spaces(pad_right, pad_style);
            } else {
                try lines.put_spaces(col_w, pad_style);
            }
            try lines.put_spaces(1, pad_style);
        }
        try lines.put("│", outer_border, false);
        try lines.newline();
    }
}

fn draw_hrule(
    lines: *Screen.Lines,
    margin: u16,
    widths: []const u16,
    left: []const u8,
    mid: []const u8,
    right: []const u8,
    style: Style,
) !void {
    if (margin > 0) try lines.put_spaces(margin, .{});
    try lines.put(left, style, false);
    for (widths, 0..) |w, c| {
        if (c > 0) try lines.put(mid, style, false);
        try lines.put_repeat("─", w + 2, style);
    }
    try lines.put(right, style, false);
    try lines.newline();
}

fn draw_stacked(
    lines: *Screen.Lines,
    pool: *const StyledPool,
    spans: []const CellSpan,
    cols: usize,
    body_count: usize,
    margin: u16,
    avail_w: u16,
    prose_style: Style,
) !void {
    if (lines.width == 0 or avail_w == 0) return;
    const gpa = lines.output.allocator;
    const card_w: u16 = avail_w;
    const border_style: Style = .{ .fg = lines.palette.border };
    const label_style: Style = .{ .fg = lines.palette.strong, .mods = .{ .bold = true } };
    const colon_style: Style = .{ .fg = lines.palette.muted };
    const cont_extra: u16 = @min(@as(u16, 2), card_w -| 1);
    const cont_margin: u16 = margin + cont_extra;
    const cont_w: u16 = @max(@as(u16, 1), card_w -| cont_extra);

    var wrap_buf: std.ArrayList(WrapSlice) = .empty;
    defer wrap_buf.deinit(gpa);

    if (body_count == 0) {
        for (0..cols) |c| {
            const h_bytes = pool.bytes.items[spans[c].text_start..][0..spans[c].text_len];
            wrap_buf.clearRetainingCapacity();
            try wrap_cell_slices(gpa, h_bytes, card_w, lines.method, &wrap_buf);
            const h_styled: Screen.StyledText = .{
                .bytes = h_bytes,
                .plain = label_style,
            };
            for (wrap_buf.items) |slice| {
                if (margin > 0) try lines.put_spaces(margin, .{});
                _ = try put_cell_slice(lines, h_styled.slice(slice.start, slice.end), card_w);
                try lines.newline();
            }
        }
        return;
    }

    for (0..body_count) |r| {
        if (r > 0) {
            if (margin > 0) try lines.put_spaces(margin, .{});
            try lines.put_repeat("─", card_w, border_style);
            try lines.newline();
        }
        for (0..cols) |c| {
            const h_span = spans[c];
            const h_bytes = pool.bytes.items[h_span.text_start..][0..h_span.text_len];
            const v_span = spans[(r + 1) * cols + c];
            const v_bytes = pool.bytes.items[v_span.text_start..][0..v_span.text_len];
            const v_styled = pool.styled_text(v_span, prose_style);

            const label_total: u32 = @as(u32, h_span.width) + 2; // "Header: "
            if (label_total + 2 <= card_w) {
                const first_val_w: u16 = @intCast(card_w - label_total);
                wrap_buf.clearRetainingCapacity();
                try wrap_cell_slices_first(
                    gpa,
                    v_bytes,
                    first_val_w,
                    cont_w,
                    lines.method,
                    &wrap_buf,
                );
                for (wrap_buf.items, 0..) |slice, idx| {
                    if (idx == 0) {
                        if (margin > 0) try lines.put_spaces(margin, .{});
                        const h_plain: Screen.StyledText = .{
                            .bytes = h_bytes,
                            .plain = label_style,
                        };
                        _ = try put_cell_slice(lines, h_plain, h_span.width);
                        try lines.put(": ", colon_style, false);
                        _ = try put_cell_slice(
                            lines,
                            v_styled.slice(slice.start, slice.end),
                            first_val_w,
                        );
                    } else {
                        if (cont_margin > 0) try lines.put_spaces(cont_margin, .{});
                        _ = try put_cell_slice(
                            lines,
                            v_styled.slice(slice.start, slice.end),
                            cont_w,
                        );
                    }
                    try lines.newline();
                }
            } else {
                // Header label alone fills the narrow viewport: put header then indented value.
                const has_colon = card_w >= 2;
                const head_w: u16 = if (has_colon) card_w - 1 else card_w;
                if (h_bytes.len > 0 or has_colon) {
                    wrap_buf.clearRetainingCapacity();
                    try wrap_cell_slices(gpa, h_bytes, head_w, lines.method, &wrap_buf);
                    const h_plain: Screen.StyledText = .{
                        .bytes = h_bytes,
                        .plain = label_style,
                    };
                    for (wrap_buf.items, 0..) |slice, idx| {
                        if (margin > 0) try lines.put_spaces(margin, .{});
                        _ = try put_cell_slice(
                            lines,
                            h_plain.slice(slice.start, slice.end),
                            head_w,
                        );
                        if (has_colon and idx + 1 == wrap_buf.items.len) {
                            try lines.put(":", colon_style, false);
                        }
                        try lines.newline();
                    }
                }
                if (v_bytes.len > 0) {
                    wrap_buf.clearRetainingCapacity();
                    try wrap_cell_slices(gpa, v_bytes, cont_w, lines.method, &wrap_buf);
                    for (wrap_buf.items) |slice| {
                        if (cont_margin > 0) try lines.put_spaces(cont_margin, .{});
                        _ = try put_cell_slice(
                            lines,
                            v_styled.slice(slice.start, slice.end),
                            cont_w,
                        );
                        try lines.newline();
                    }
                }
            }
        }
    }
}

fn put_cell_slice(
    lines: *Screen.Lines,
    styled: Screen.StyledText,
    max_w: u16,
) !u16 {
    var col: u16 = 0;
    var seg: cells.Segmenter = .{ .text = styled.bytes, .method = lines.method };
    for (0..styled.bytes.len) |_| {
        const offset = seg.position;
        const grapheme = seg.next() orelse break;
        if (@as(u32, col) + grapheme.width > max_w) break;
        if (@as(u32, lines.column) + grapheme.width > lines.width) break;
        const style = if (styled.styles.len == 0) styled.plain else styled.styles[offset];
        const url = styled.link_at(offset);
        try lines.apply_link(url);
        try lines.put_grapheme(&grapheme, style);
        col += grapheme.width;
    }
    if (lines.active_link.len > 0) try lines.apply_link("");
    return col;
}

fn wrap_cell_slices(
    gpa: Allocator,
    bytes: []const u8,
    max_w: u16,
    method: cells.WidthMethod,
    out: *std.ArrayList(WrapSlice),
) !void {
    try wrap_cell_slices_first(gpa, bytes, max_w, max_w, method, out);
}

fn wrap_cell_slices_first(
    gpa: Allocator,
    bytes: []const u8,
    first_w: u16,
    cont_w: u16,
    method: cells.WidthMethod,
    out: *std.ArrayList(WrapSlice),
) !void {
    if (bytes.len == 0) {
        try out.append(gpa, .{ .start = 0, .end = 0, .width = 0 });
        return;
    }
    const init_limit: u16 = @max(@as(u16, 1), first_w);
    const full_w = cells.display_width_capped(bytes, method, init_limit);
    if (full_w <= init_limit) {
        try out.append(gpa, .{
            .start = 0,
            .end = @intCast(bytes.len),
            .width = @intCast(full_w),
        });
        return;
    }

    var pos: usize = 0;
    var line_idx: usize = 0;
    while (pos < bytes.len) {
        if (line_idx > 0) {
            while (pos < bytes.len and bytes[pos] == ' ') pos += 1;
            if (pos >= bytes.len) break;
        }
        const limit: u16 = @max(@as(u16, 1), if (line_idx == 0) first_w else cont_w);
        const line_start = pos;
        var seg: cells.Segmenter = .{
            .text = bytes,
            .position = pos,
            .method = method,
        };
        var cur_w: u16 = 0;
        var has_break = false;
        var in_space = false;
        var break_end: usize = line_start;
        var break_next: usize = line_start;
        var break_w: u16 = 0;
        var broke = false;

        for (0..bytes.len - line_start) |_| {
            const g_start = seg.position;
            const grapheme = seg.next() orelse break;
            const is_space = grapheme.codepoints == 1 and grapheme.first == ' ';

            if (cur_w + grapheme.width <= limit) {
                if (is_space) {
                    if (!in_space) {
                        has_break = true;
                        break_end = g_start;
                        break_w = cur_w;
                        in_space = true;
                    }
                    break_next = seg.position;
                } else {
                    in_space = false;
                }
                cur_w += grapheme.width;
                continue;
            }

            // Exceeds `limit`: choose word break or hard break.
            if (is_space) {
                const slice_end = if (in_space and has_break) break_end else g_start;
                const slice_w = if (in_space and has_break) break_w else cur_w;
                try out.append(gpa, .{
                    .start = @intCast(line_start),
                    .end = @intCast(slice_end),
                    .width = slice_w,
                });
                pos = seg.position;
                broke = true;
                break;
            }
            if (has_break and break_w > 0) {
                try out.append(gpa, .{
                    .start = @intCast(line_start),
                    .end = @intCast(break_end),
                    .width = break_w,
                });
                pos = break_next;
                broke = true;
                break;
            }
            if (cur_w > 0) {
                try out.append(gpa, .{
                    .start = @intCast(line_start),
                    .end = @intCast(g_start),
                    .width = cur_w,
                });
                pos = g_start;
                broke = true;
                break;
            }
            // Single grapheme wider than `limit`: consume it to guarantee progress.
            try out.append(gpa, .{
                .start = @intCast(line_start),
                .end = @intCast(seg.position),
                .width = grapheme.width,
            });
            pos = seg.position;
            broke = true;
            break;
        }

        if (!broke) {
            const end_pos = if (in_space and has_break) break_end else bytes.len;
            const end_w = if (in_space and has_break) break_w else cur_w;
            try out.append(gpa, .{
                .start = @intCast(line_start),
                .end = @intCast(end_pos),
                .width = end_w,
            });
            break;
        }
        assert(pos > line_start);
        line_idx += 1;
    }

    if (out.items.len == 0) {
        try out.append(gpa, .{ .start = 0, .end = 0, .width = 0 });
    }
}

const testing = std.testing;

const GridCapture = struct {
    buf: cells.Buffer,
    line_count: usize,

    fn deinit(cap: *GridCapture, gpa: Allocator) void {
        cap.buf.deinit(gpa);
    }

    fn cell_cp(cap: *const GridCapture, x: u16, y: u16) u21 {
        const idx = @as(usize, y) * cap.buf.cols + x;
        const t = cap.buf.cells.items(.text)[idx];
        return switch (t) {
            .blank => ' ',
            .tail => 0,
            else => if (t.is_cluster()) 0 else @intCast(@backingInt(t)),
        };
    }

    fn cell_style(cap: *const GridCapture, x: u16, y: u16) Style {
        const idx = @as(usize, y) * cap.buf.cols + x;
        return cap.buf.cells.items(.style)[idx];
    }

    fn row_string(cap: *const GridCapture, gpa: Allocator, y: u16) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        const slice = cap.buf.cells.slice();
        const texts = slice.items(.text);
        const widths = slice.items(.width);
        const base = @as(usize, y) * cap.buf.cols;
        var last_non_blank: usize = 0;
        for (0..cap.buf.cols) |x| {
            const t = texts[base + x];
            if (t == .tail or widths[base + x] == 0) continue;
            if (t == .blank) {
                try out.append(gpa, ' ');
                continue;
            }
            if (t.is_cluster()) {
                const off = t.cluster_offset();
                const len = cap.buf.graphemes.items[off];
                try out.appendSlice(gpa, cap.buf.graphemes.items[off + 1 ..][0..len]);
            } else {
                var enc: [4]u8 = undefined;
                const cp: u21 = @intCast(@backingInt(t));
                const n = std.unicode.utf8Encode(cp, &enc) catch continue;
                try out.appendSlice(gpa, enc[0..n]);
            }
            last_non_blank = out.items.len;
        }
        out.shrinkRetainingCapacity(last_non_blank);
        return out.toOwnedSlice(gpa);
    }
};

fn render_markdown_to_grid(
    gpa: Allocator,
    src: []const u8,
    cols: u16,
    rows: u16,
) !GridCapture {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const pal = theme.palette(.targino);
    var lines = Screen.Lines.init(arena, cols - 1, .grapheme_cluster, .truecolor, pal);
    const prose: Style = .{ .fg = pal.text };
    var content = markdown.Lines.init(src, true);
    for (0..src.len + 1) |_| {
        const line = content.next() orelse break;
        const bytes = content.bytes(line);
        switch (line.kind) {
            .table_head => try draw(&lines, &content, line, prose),
            .table_body => {},
            else => {
                if (bytes.len > 0) try lines.put(bytes, prose, true);
                try lines.newline();
            },
        }
    }

    var buf = try cells.Buffer.init(gpa, cols, rows);
    errdefer buf.deinit(gpa);
    Screen.paint_lines(&buf, &lines, 0, @min(lines.lines.items.len, rows), 0);
    return .{ .buf = buf, .line_count = lines.lines.items.len };
}

fn find_box_columns(cap: *const GridCapture, y: u16, out: []u16) usize {
    var count: usize = 0;
    for (0..cap.buf.cols) |x| {
        const cp = cap.cell_cp(@intCast(x), y);
        if (cp == '┌' or cp == '┬' or cp == '┐' or
            cp == '├' or cp == '┼' or cp == '┤' or
            cp == '└' or cp == '┴' or cp == '┘' or cp == '│')
        {
            if (count < out.len) out[count] = @intCast(x);
            count += 1;
        }
    }
    return count;
}

test "table_render: 120x40 box-drawing alignment, inline styles, escaped pipes, links, spacing" {
    const gpa = testing.allocator;
    const src =
        "Intro line\n" ++
        "Name | Center | Score | Code\n" ++
        ":--- | :---: | ---: | ---\n" ++
        "**Alpha** | mid | 42 | `x|y`\n" ++
        "a \\| b | [docs](https://example.com) | 100 | *ok*\n" ++
        "After line";

    var cap = try render_markdown_to_grid(gpa, src, 120, 40);
    defer cap.deinit(gpa);

    // Row 0: "Intro line", Row 1: blank, Row 2: top border, Row 3: header,
    // Row 4: mid border, Row 5: body 0, Row 6: body 1, Row 7: bottom border,
    // Row 8: blank, Row 9: "After line".
    const r0 = try cap.row_string(gpa, 0);
    defer gpa.free(r0);
    try testing.expectEqualStrings("Intro line", r0);

    const r1 = try cap.row_string(gpa, 1);
    defer gpa.free(r1);
    try testing.expectEqualStrings("", r1);

    const r8 = try cap.row_string(gpa, 8);
    defer gpa.free(r8);
    try testing.expectEqualStrings("", r8);

    const r9 = try cap.row_string(gpa, 9);
    defer gpa.free(r9);
    try testing.expectEqualStrings("After line", r9);

    // Every table row (2..7) has identical border/vertical-bar column positions starting at x=2.
    var top_cols: [8]u16 = undefined;
    const n_bars = find_box_columns(&cap, 2, &top_cols);
    try testing.expectEqual(@as(usize, 5), n_bars);
    try testing.expectEqual(@as(u16, 2), top_cols[0]);
    for (3..8) |row_idx| {
        var row_cols: [8]u16 = undefined;
        try testing.expectEqual(n_bars, find_box_columns(&cap, @intCast(row_idx), &row_cols));
        try testing.expectEqualSlices(u16, top_cols[0..n_bars], row_cols[0..n_bars]);
    }

    // Header row (y=3) is bold on palette.surface.
    const pal = theme.palette(.targino);
    const head_cell_style = cap.cell_style(top_cols[0] + 2, 3);
    try testing.expect(head_cell_style.mods.bold);
    try testing.expectEqual(pal.surface, head_cell_style.bg);

    // Check left, center, and right alignment on body row 0 (y=5).
    const body0 = try cap.row_string(gpa, 5);
    defer gpa.free(body0);
    try testing.expect(std.mem.find(u8, body0, "│ Alpha │") != null);
    try testing.expect(std.mem.find(u8, body0, "│  mid   │") != null);
    try testing.expect(std.mem.find(u8, body0, "│    42 │") != null);
    try testing.expect(std.mem.find(u8, body0, "│ x|y  │") != null);

    // Inline code `x|y` uses palette.inline_code fg.
    const code_x = top_cols[3] + 2;
    try testing.expectEqual(@as(u21, 'x'), cap.cell_cp(code_x, 5));
    try testing.expectEqual(pal.inline_code, cap.cell_style(code_x, 5).fg);

    // Escaped pipe `a \| b` renders as `a | b` without backslash, and link has OSC 8 link id.
    const body1 = try cap.row_string(gpa, 6);
    defer gpa.free(body1);
    try testing.expect(std.mem.find(u8, body1, "│ a | b │") != null);
    try testing.expect(std.mem.find(u8, body1, "\\|") == null);
    const docs_x = top_cols[1] + 3;
    try testing.expectEqual(@as(u21, 'd'), cap.cell_cp(docs_x, 6));
    try testing.expect(cap.cell_style(docs_x, 6).link != .none);
    // Border bar after link has no leaked hyperlink.
    try testing.expectEqual(cells.LinkId.none, cap.cell_style(top_cols[2], 6).link);
}

test "table_render: 80x24 water-filling shrink, word-wrapping, row separators, and ragged rows" {
    const gpa = testing.allocator;
    const src =
        "| ID | Status | Description |\n" ++
        "|---:|:---:|:---|\n" ++
        "| 1 | ok | Short row |\n" ++
        "| 2 | warn | This description is intentionally quite long so that the wide " ++
        "column must wrap cleanly across multiple terminal lines |\n" ++
        "| 3 |\n" ++
        "| 4 | ok | Normal | excess ignored |";

    var cap = try render_markdown_to_grid(gpa, src, 80, 24);
    defer cap.deinit(gpa);

    var top_cols: [8]u16 = undefined;
    const n_bars = find_box_columns(&cap, 0, &top_cols);
    try testing.expectEqual(@as(usize, 4), n_bars);
    try testing.expectEqual(@as(u16, 2), top_cols[0]);
    try testing.expect(top_cols[3] < 79);

    // Narrow columns ID (natural 2) and Status (natural 6) stay unwrapped at natural width.
    try testing.expectEqual(@as(u16, 2 + 3), top_cols[1] - top_cols[0]);
    try testing.expectEqual(@as(u16, 6 + 3), top_cols[2] - top_cols[1]);

    // Verify exact border alignment on every row of the table and presence of wrapped separators.
    var mid_rules: usize = 0;
    var bottom_y: ?u16 = null;
    for (0..24) |y_idx| {
        const y: u16 = @intCast(y_idx);
        const cp = cap.cell_cp(2, y);
        if (cp == ' ') break;
        var row_cols: [8]u16 = undefined;
        try testing.expectEqual(n_bars, find_box_columns(&cap, y, &row_cols));
        try testing.expectEqualSlices(u16, top_cols[0..n_bars], row_cols[0..n_bars]);
        if (cp == '├') mid_rules += 1;
        if (cp == '└') {
            bottom_y = y;
            break;
        }
    }
    try testing.expect(bottom_y != null);
    // 1 rule after header + 1 before wrapped row 2 + 1 after wrapped row 2 = 3 mid rules.
    try testing.expectEqual(@as(usize, 3), mid_rules);
    // Ragged row 4 excess cell is dropped.
    for (0..bottom_y.?) |y_idx| {
        const line = try cap.row_string(gpa, @intCast(y_idx));
        defer gpa.free(line);
        try testing.expect(std.mem.find(u8, line, "excess") == null);
    }
}

test "table_render: CJK and wide chars keep exact vertical border alignment" {
    const gpa = testing.allocator;
    const src =
        "| 項目 | 説明 | 値 |\n" ++
        "| --- | --- | ---: |\n" ++
        "| 日本語 | 漢字テスト文字列と説明文が折り返される | 123 |\n" ++
        "| 🚀 | 普通 | 9 |";

    var cap = try render_markdown_to_grid(gpa, src, 44, 20);
    defer cap.deinit(gpa);

    var top_cols: [8]u16 = undefined;
    const n_bars = find_box_columns(&cap, 0, &top_cols);
    try testing.expectEqual(@as(usize, 4), n_bars);
    try testing.expect(top_cols[3] < 43);

    var saw_bottom = false;
    for (1..20) |y_idx| {
        const y: u16 = @intCast(y_idx);
        const cp = cap.cell_cp(2, y);
        if (cp == ' ') break;
        var row_cols: [8]u16 = undefined;
        try testing.expectEqual(n_bars, find_box_columns(&cap, y, &row_cols));
        try testing.expectEqualSlices(u16, top_cols[0..n_bars], row_cols[0..n_bars]);
        if (cp == '└') {
            saw_bottom = true;
            break;
        }
    }
    try testing.expect(saw_bottom);
}

test "table_render: 44x20 ultra-narrow viewport falls back to stacked card-per-row" {
    const gpa = testing.allocator;
    // 6 columns: overhead = 3*6 + 1 = 19, avail_w = 43 - 2 = 41, inner_w = 22 < 6*4 = 24.
    const src =
        "A | B | C | D | E | F\n" ++
        "--- | --- | --- | --- | --- | ---\n" ++
        "one | two | three | four | five | six\n" ++
        "alpha | beta | gamma | delta | eps | zeta";

    var cap = try render_markdown_to_grid(gpa, src, 44, 24);
    defer cap.deinit(gpa);

    var saw_header_pair = false;
    var saw_divider = false;
    var saw_second_row = false;
    for (0..24) |y_idx| {
        const line = try cap.row_string(gpa, @intCast(y_idx));
        defer gpa.free(line);
        // Zero broken box-drawing grid borders.
        try testing.expect(std.mem.find(u8, line, "┌") == null);
        try testing.expect(std.mem.find(u8, line, "│") == null);
        try testing.expect(std.mem.find(u8, line, "└") == null);
        if (std.mem.find(u8, line, "A: one") != null) saw_header_pair = true;
        if (std.mem.find(u8, line, "────") != null) saw_divider = true;
        if (std.mem.find(u8, line, "F: zeta") != null) saw_second_row = true;
    }
    try testing.expect(saw_header_pair);
    try testing.expect(saw_divider);
    try testing.expect(saw_second_row);
}

test "table_render: TABLE_ROWS_MAX cap emits muted overflow footer and keeps trailing text" {
    const gpa = testing.allocator;
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(gpa);
    try src.appendSlice(gpa, "| K | V |\n|---|---|\n");
    for (0..TABLE_ROWS_MAX + 4) |i| {
        var row_buf: [32]u8 = undefined;
        const row = try std.mem.print(&row_buf, "| r{d} | val |\n", .{i});
        try src.appendSlice(gpa, row);
    }
    try src.appendSlice(gpa, "Trailing line");

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const pal = theme.palette(.targino);
    var lines = Screen.Lines.init(arena, 79, .grapheme_cluster, .truecolor, pal);
    const prose: Style = .{ .fg = pal.text };
    var content = markdown.Lines.init(src.items, true);
    while (content.next()) |line| {
        switch (line.kind) {
            .table_head => try draw(&lines, &content, line, prose),
            .table_body => {},
            else => {
                try lines.put(content.bytes(line), prose, true);
                try lines.newline();
            },
        }
    }

    // Top + Header + Mid + 256 body + Bottom + Footer + Blank + Trailing = 263 lines.
    try testing.expectEqual(@as(usize, TABLE_ROWS_MAX + 7), lines.lines.items.len);
    const raw_output = lines.output.writer.buffered();
    try testing.expect(std.mem.find(u8, raw_output, "… (+4 more rows)") != null);
    try testing.expect(std.mem.find(u8, raw_output, "Trailing line") != null);
}

test "table_render: solve_column_widths edge cases" {
    // Pass 2 water-filling snapshot: {6,6,6,20} with avail_w=32 (overhead=13, inner_w=19)
    // locks cols 0..2 at 4 and gives col 3 the remaining 7 cols instead of crushing it to 4.
    {
        var out: [4]u16 = @splat(0);
        const nat = [_]u16{ 6, 6, 6, 20 };
        try testing.expect(solve_column_widths(&nat, 32, &out));
        try testing.expectEqualSlices(u16, &.{ 4, 4, 4, 7 }, &out);
    }

    // Zero/under-overhead viewports must return false even when natural widths sum to 0.
    {
        var out: [2]u16 = @splat(0);
        const zeros = [_]u16{ 0, 0 };
        try testing.expect(!solve_column_widths(&zeros, 0, &out));
        try testing.expect(!solve_column_widths(&zeros, 1, &out));
        try testing.expect(!solve_column_widths(&zeros, 6, &out));
        try testing.expect(solve_column_widths(&zeros, 7, &out));
    }

    // Single column edge cases: overhead = 4.
    {
        var out: [1]u16 = @splat(0);
        const nat = [_]u16{10};
        try testing.expect(solve_column_widths(&nat, 14, &out));
        try testing.expectEqual(@as(u16, 10), out[0]);
        try testing.expect(solve_column_widths(&nat, 8, &out));
        try testing.expectEqual(@as(u16, 4), out[0]);
        try testing.expect(!solve_column_widths(&nat, 7, &out));
    }

    // Max 16 columns: overhead = 49, minimum inner_w = 64 -> avail_w >= 113.
    {
        var out: [markdown.TABLE_COLUMNS_MAX]u16 = @splat(0);
        const nat: [markdown.TABLE_COLUMNS_MAX]u16 = @splat(10);
        try testing.expect(!solve_column_widths(&nat, 112, &out));
        try testing.expect(solve_column_widths(&nat, 113, &out));
        for (out) |w| try testing.expectEqual(@as(u16, 4), w);
    }
}

test "table_render: width 0 and 1 viewports and long unbreakable words" {
    const gpa = testing.allocator;
    const pal = theme.palette(.targino);
    const prose: Style = .{ .fg = pal.text };

    // Width 0: consumes the table without emitting cells, leaving trailing text intact.
    {
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const src = "| A | B |\n|---|---|\n| 1 | 2 |\nAfter";
        var lines = Screen.Lines.init(arena, 0, .grapheme_cluster, .truecolor, pal);
        var content = markdown.Lines.init(src, true);
        var saw_after = false;
        while (content.next()) |line| {
            switch (line.kind) {
                .table_head => try draw(&lines, &content, line, prose),
                .table_body => return error.UnconsumedTableBody,
                else => {
                    if (std.mem.eql(u8, content.bytes(line), "After")) saw_after = true;
                },
            }
        }
        try testing.expect(saw_after);
        try testing.expectEqual(@as(usize, 0), lines.cells.items.len);
        try testing.expectEqual(@as(usize, 0), lines.lines.items.len);
    }

    // Width 1: stacked card emits 1-char header/value slices without blank lines or lone ':'.
    // Width 1 (`cols = 2`, so `lines.width = cols - 1 = 1`): stacked card emits 1-char
    // header/value slices without blank lines, lone ':', or cells at x >= 1.
    {
        const src = "| Ab | Xy |\n|---|---|\n| 12 | 中 |";
        var cap = try render_markdown_to_grid(gpa, src, 2, 40);
        defer cap.deinit(gpa);
        try testing.expect(cap.line_count >= 5);
        var saw_a = false;
        var saw_b = false;
        var saw_1 = false;
        for (0..cap.line_count - 1) |y| {
            const row = try cap.row_string(gpa, @intCast(y));
            defer gpa.free(row);
            try testing.expect(!std.mem.eql(u8, row, ":"));
            try testing.expectEqual(@as(u21, ' '), cap.cell_cp(1, @intCast(y)));
            if (std.mem.eql(u8, row, "A")) saw_a = true;
            if (std.mem.eql(u8, row, "b")) saw_b = true;
            if (std.mem.eql(u8, row, "1")) saw_1 = true;
        }
        try testing.expect(saw_a and saw_b and saw_1);
        // Header lines for "Ab" must not produce blank lines before value lines.
        const r0 = try cap.row_string(gpa, 0);
        defer gpa.free(r0);
        const r1 = try cap.row_string(gpa, 1);
        defer gpa.free(r1);
        try testing.expectEqualStrings("A", r0);
        try testing.expectEqualStrings("b", r1);
    }

    // Long unbreakable word wraps cleanly inside narrow grid column without shifting borders.
    {
        const src =
            "| Key | Token |\n" ++
            "|---|---|\n" ++
            "| k | abcdefghijklmnopqrstuvwxyz0123456789 |\n";
        var cap = try render_markdown_to_grid(gpa, src, 30, 20);
        defer cap.deinit(gpa);
        const top = try cap.row_string(gpa, 0);
        defer gpa.free(top);
        try testing.expect(std.mem.startsWith(u8, top, "  ┌"));
        try testing.expect(cap.line_count >= 7);
        // Every body/header row keeps the exact same '│' column x-positions.
        var bar_xs: [3]u16 = undefined;
        var bar_n: usize = 0;
        for (0..30) |x| {
            if (cap.cell_cp(@intCast(x), 1) == '│') {
                bar_xs[bar_n] = @intCast(x);
                bar_n += 1;
            }
        }
        try testing.expectEqual(@as(usize, 3), bar_n);
        for (3..cap.line_count - 2) |y| {
            for (bar_xs) |bx| {
                try testing.expectEqual(@as(u21, '│'), cap.cell_cp(bx, @intCast(y)));
            }
        }
    }
}
