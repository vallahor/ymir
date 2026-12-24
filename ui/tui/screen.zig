//! Lay out the chat in terminal cells. Write displaced chat lines to the primary scrollback.
const std = @import("std");
const client_file = @import("ymir_client");
const markdown = client_file.markdown;
const lua_format = client_file.lua_format;
const script_card = client_file.script_card;
const timeline = client_file.timeline;
const status_file = client_file.status;
const wire = client_file.wire;
const usage_format = client_file.usage_format;
const ProviderUsage = client_file.ProviderUsage;
const App = @import("app.zig");
const Subagents = @import("subagents.zig");
const popup = @import("popup.zig");
const hit = @import("hit.zig");
const cells = @import("cells.zig");
const diff = @import("diff.zig");
const theme = @import("theme.zig");
const tty = @import("tty.zig");
const activity = @import("activity.zig");
const table_render = @import("table_render.zig");
const graphics = @import("graphics.zig");
const Attachments = @import("attachments.zig");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Color = cells.Color;
const Style = cells.Style;
const Screen = @This();
const assert = std.debug.assert;

const BODY_BYTES_MAX = 64 << 10;
const CHAT_BYTES_MAX = 2 << 20;
const CHAT_ITEMS_MAX = 4096;
const SCROLLBACK_LINES_MAX = 2048;
const PROMPT_ROWS_MAX = 8;
/// Lines of the code, and of the output, that an open script card shows after Alt+A.
const SCRIPT_LINES_MAX: u32 = 4000;
/// The rows of the images above the prompt text.
const ATTACH_ROWS_MAX = 4;
const ATTACH_HINT = " · Backspace at the start: remove";
const COLLAPSE_OUTPUT_LINES: usize = 6;
const COLLAPSE_DIFF_LINES: usize = 12;
const EXPANDED_LINES_MAX: usize = 200;
const TAB_COLUMNS: u16 = @intCast(markdown.TAB_COLUMNS);
/// Calls that an open script card shows after Alt+A.
const NESTED_CHILDREN_MAX: u32 = 64;
pub const KEY_HINT_LINE =
    "/ commands · ? help · Ctrl+O tools · Ctrl+L model · Ctrl+S subagents · F3 usage";
const KEY_HINT_MED =
    "/ commands · ? help · Ctrl+O tools · Ctrl+L model · Ctrl+S agents";
const KEY_HINT_SHORT = "/ commands · ? help · Ctrl+L model";
const KEY_HINT_TINY = "/ cmds · ? help";
const PROMPT_PLACEHOLDER = "Ask anything… (/ for commands)";
/// The chat line while the snapshot of the session has not come.
const LOADING_LINE = "Loading session…";
/// The line below a turn that failed: the key that takes its prompt back.
const SEND_AGAIN_LINE = "Up: edit the last prompt and send it again";

fn hint_line_for_width(usable: u16) []const u8 {
    if (usable >= 79) return KEY_HINT_LINE;
    if (usable >= 65) return KEY_HINT_MED;
    if (usable >= 34) return KEY_HINT_SHORT;
    if (usable >= 15) return KEY_HINT_TINY;
    return "? help";
}
const VIEW_MARGIN_LINES = 8;
const RESET = "\x1b[0m";
const SYNC_START = "\x1b[?2026h\x1b[?25l";
const SYNC_END = "\x1b[?2026l";

const Position = struct { x: u16, y: u32 };
const Key = struct {
    item: u32,
    part: u32,

    fn after(key: Key, before: Key) bool {
        if (key.item != before.item) return key.item > before.item;
        return key.part > before.part;
    }
};
const Line = struct { end: u32, cells_end: u32, key: Key };

/// A cell of a laid-out line, for the frame buffer.
const LineCell = struct {
    x: u16,
    /// Non-zero for single-codepoint cells (ASCII, box-drawing, icons, CJK): avoids `cell_text`
    /// storage and skips re-segmentation during `paint_lines`.
    codepoint: u21 = 0,
    width: u2 = 1,
    /// Multi-codepoint cluster in `Lines.cell_text`; len 0 with `codepoint == 0`: blank.
    text_start: u32 = 0,
    text_len: u8 = 0,
    style: Style,
    link: []const u8,
};

/// The chat lines that may still go to the scrollback, and so need a layout.
const Spool = union(enum) {
    /// None: an overlay or a popup is open.
    off,
    /// Nothing went yet: up to `SCROLLBACK_LINES_MAX` lines above the visible ones.
    all,
    /// The lines after this one.
    after: Key,
};

pub const LinkSpan = struct {
    start: u32,
    end: u32,
    url: []const u8,
};

pub const StyledText = struct {
    bytes: []const u8,
    plain: Style,
    styles: []const Style = &.{},
    links: []const LinkSpan = &.{},
    base_offset: usize = 0,

    pub fn slice(text: StyledText, start: usize, end: usize) StyledText {
        return .{
            .bytes = text.bytes[start..end],
            .plain = text.plain,
            .styles = if (text.styles.len == 0) &.{} else text.styles[start..end],
            .links = text.links,
            .base_offset = text.base_offset + start,
        };
    }

    pub fn link_at(text: StyledText, local_offset: usize) []const u8 {
        if (text.links.len == 0) return "";
        const pos = text.base_offset + local_offset;
        for (text.links) |span| {
            if (pos >= span.start and pos < span.end) return span.url;
        }
        return "";
    }
};

pub const Lines = struct {
    output: Writer.Allocating,
    lines: std.ArrayList(Line) = .empty,
    text_bytes: std.ArrayList(u8) = .empty,
    text_styles: std.ArrayList(Style) = .empty,
    text_links: std.ArrayList(LinkSpan) = .empty,
    /// The cells of each line, for the frame buffer; `Line.cells_end` ends a line.
    cells: std.ArrayList(LineCell) = .empty,
    cell_text: std.ArrayList(u8) = .empty,
    method: cells.WidthMethod,
    depth: diff.Depth,
    palette: theme.Palette,
    style: Style = .{},
    last_raw_style: Style = .{},
    active_link: []const u8 = "",
    width: u16,
    right_pad: u16 = 0,
    column: u16 = 0,
    key: Key = .{ .item = 0, .part = 0 },
    /// The images of the chat; null: a list or a dialog, which shows none.
    images: ?*graphics = null,
    pub fn init(
        arena: Allocator,
        width: u16,
        method: cells.WidthMethod,
        depth: diff.Depth,
        palette: theme.Palette,
    ) Lines {
        return .{
            .output = .init(arena),
            .width = width,
            .method = method,
            .depth = depth,
            .palette = palette,
        };
    }

    /// Empty again, for the layout of another part.
    fn reset(lines: *Lines) void {
        lines.output.clearRetainingCapacity();
        lines.lines.clearRetainingCapacity();
        lines.cells.clearRetainingCapacity();
        lines.cell_text.clearRetainingCapacity();
        lines.style = .{};
        lines.last_raw_style = .{};
        lines.active_link = "";
        lines.right_pad = 0;
        lines.column = 0;
    }

    pub fn record_blank(lines: *Lines, x: u16, style: Style) Allocator.Error!void {
        if (style.eql(.{}) and lines.active_link.len == 0) return;
        try lines.cells.append(lines.output.allocator, .{
            .x = x,
            .text_start = 0,
            .text_len = 0,
            .style = style,
            .link = lines.active_link,
        });
    }

    fn record_grapheme(lines: *Lines, x: u16, grapheme: *const cells.Grapheme, style: Style) !void {
        if (grapheme.width == 0) return;
        const space = grapheme.codepoints == 1 and grapheme.first == ' ';
        if (grapheme.too_long or space) {
            for (0..grapheme.width) |offset| {
                try lines.record_blank(x + @as(u16, @intCast(offset)), style);
            }
            return;
        }
        const arena = lines.output.allocator;
        if (grapheme.codepoints == 1) {
            try lines.cells.append(arena, .{
                .x = x,
                .codepoint = grapheme.first,
                .width = grapheme.width,
                .style = style,
                .link = lines.active_link,
            });
            return;
        }
        const start: u32 = @intCast(lines.cell_text.items.len);
        try lines.cell_text.appendSlice(arena, grapheme.slice());
        try lines.cells.append(arena, .{
            .x = x,
            .codepoint = 0,
            .width = grapheme.width,
            .text_start = start,
            .text_len = @intCast(grapheme.slice().len),
            .style = style,
            .link = lines.active_link,
        });
    }

    fn s_normal(lines: *const Lines) Style {
        return .{ .fg = lines.palette.text };
    }

    fn s_bold(lines: *const Lines) Style {
        return .{ .fg = lines.palette.strong, .mods = .{ .bold = true } };
    }

    fn s_dim(lines: *const Lines) Style {
        return .{ .fg = lines.palette.muted, .mods = .{ .dim = true } };
    }

    fn s_code(lines: *const Lines) Style {
        return .{ .fg = lines.palette.inline_code };
    }

    fn row_text(lines: *const Lines, index: usize) []const u8 {
        const start = if (index > 0) lines.lines.items[index - 1].end else 0;
        return lines.output.writer.buffer[start..lines.lines.items[index].end];
    }

    /// Copies the rows `first` to `end` of another layout of the same width.
    fn put_rows(lines: *Lines, from: *const Lines, first: usize, end: usize) !void {
        assert(lines.column == 0);
        assert(lines.width == from.width);
        const arena = lines.output.allocator;
        for (first..end) |index| {
            try lines.output.writer.writeAll(from.row_text(index));
            const cells_first = if (index > 0) from.lines.items[index - 1].cells_end else 0;
            const row_cells = from.cells.items[cells_first..from.lines.items[index].cells_end];
            for (row_cells) |cell| {
                var copy = cell;
                copy.text_start = @intCast(lines.cell_text.items.len);
                const text = from.cell_text.items[cell.text_start..][0..cell.text_len];
                try lines.cell_text.appendSlice(arena, text);
                try lines.cells.append(arena, copy);
            }
            try lines.newline();
        }
    }

    fn apply_style(lines: *Lines, style: Style) !void {
        if (style.eql(lines.last_raw_style)) return;
        lines.last_raw_style = style;
        lines.style = try theme.write_sgr(&lines.output.writer, lines.style, style, lines.depth);
    }

    pub fn apply_link(lines: *Lines, url: []const u8) UsageError!void {
        if (std.mem.eql(u8, lines.active_link, url)) return;
        const w = &lines.output.writer;
        if (lines.active_link.len > 0) try theme.write_link_close(w);
        if (url.len > 0) try theme.write_link_open(w, url);
        lines.active_link = url;
    }

    pub fn newline(lines: *Lines) UsageError!void {
        const w = &lines.output.writer;
        if (lines.active_link.len > 0) {
            try theme.write_link_close(w);
            lines.active_link = "";
        }
        if (!lines.style.eql(.{})) {
            try w.writeAll(RESET);
            lines.style = .{};
        }
        lines.last_raw_style = .{};
        try lines.lines.append(lines.output.allocator, .{
            .end = @intCast(w.end),
            .cells_end = @intCast(lines.cells.items.len),
            .key = lines.key,
        });
        lines.key.part += 1;
        lines.column = 0;
    }

    fn fill_row(lines: *Lines, bg: Color) !void {
        if (bg.kind != .default and lines.column < lines.width) {
            try lines.put_spaces(lines.width - lines.column, .{ .bg = bg });
        }
        try lines.newline();
    }

    pub fn put_spaces(lines: *Lines, count: u16, style: Style) UsageError!void {
        const limit = @min(count, lines.width -| lines.column);
        if (limit == 0) return;
        try lines.apply_style(style);
        try lines.output.writer.splatByteAll(' ', limit);
        for (0..limit) |offset| {
            try lines.record_blank(lines.column + @as(u16, @intCast(offset)), style);
        }
        lines.column += limit;
    }

    pub fn put_repeat(
        lines: *Lines,
        glyph: []const u8,
        count: u16,
        style: Style,
    ) UsageError!void {
        const limit = @min(count, lines.width -| lines.column);
        if (limit == 0) return;
        try lines.apply_style(style);
        var segmenter: cells.Segmenter = .{ .text = glyph, .method = lines.method };
        const grapheme = segmenter.next() orelse return;
        assert(grapheme.width == 1);
        for (0..limit) |offset| {
            try lines.output.writer.writeAll(glyph);
            try lines.record_grapheme(lines.column + @as(u16, @intCast(offset)), &grapheme, style);
        }
        lines.column += limit;
    }

    fn put_rule(
        lines: *Lines,
        label: []const u8,
        label_style: Style,
        rule_style: Style,
        bg: Color,
    ) !void {
        if (label.len == 0 or lines.width < 6) {
            try lines.put_repeat("─", lines.width -| lines.column, rule_style);
        } else {
            const lead: u16 = @min(2, lines.width -| lines.column);
            try lines.put_repeat("─", lead, rule_style);
            try lines.put(" ", .{ .bg = bg }, false);
            try lines.put(label, label_style, false);
            if (lines.column < lines.width) {
                try lines.put(" ", .{ .bg = bg }, false);
                try lines.put_repeat("─", lines.width -| lines.column, rule_style);
            }
        }
        try lines.fill_row(bg);
    }

    fn position(lines: *const Lines) Position {
        return .{ .x = lines.column, .y = @intCast(lines.lines.items.len) };
    }

    pub fn put(lines: *Lines, bytes: []const u8, style: Style, wrap: bool) UsageError!void {
        try lines.put_run(.{ .bytes = bytes, .plain = style }, if (wrap) 0 else null);
    }

    fn put_run(lines: *Lines, text: StyledText, indent: ?u16) !void {
        try lines.put_run_with_wrap(text, indent, "", .{}, .default);
    }

    fn put_run_with_wrap(
        lines: *Lines,
        text: StyledText,
        indent: ?u16,
        wrap_prefix: []const u8,
        wrap_prefix_style: Style,
        wrap_bg: Color,
    ) !void {
        if (std.mem.findScalar(u8, text.bytes, '\t') == null) {
            return lines.put_run_segment_with_wrap(
                text,
                indent,
                wrap_prefix,
                wrap_prefix_style,
                wrap_bg,
            );
        }
        var offset: usize = 0;
        var first = true;
        var parts = std.mem.splitScalar(u8, text.bytes, '\t');
        while (parts.next()) |part| {
            if (!first) {
                const tab_style = if (text.styles.len == 0) text.plain else text.styles[offset];
                try lines.apply_link(text.link_at(offset));
                const stop = try lines.put_tab_with_wrap(
                    tab_style,
                    indent,
                    wrap_prefix,
                    wrap_prefix_style,
                    wrap_bg,
                );
                if (stop) break;
                offset += 1;
            }
            first = false;
            if (part.len > 0) {
                try lines.put_run_segment_with_wrap(
                    text.slice(offset, offset + part.len),
                    indent,
                    wrap_prefix,
                    wrap_prefix_style,
                    wrap_bg,
                );
                offset += part.len;
            }
        }
        if (lines.active_link.len > 0) try lines.apply_link("");
    }

    fn put_tab_with_wrap(
        lines: *Lines,
        style: Style,
        indent: ?u16,
        wrap_prefix: []const u8,
        wrap_prefix_style: Style,
        wrap_bg: Color,
    ) !bool {
        const wrap_width = lines.width -| lines.right_pad;
        var remaining: u16 = TAB_COLUMNS;
        while (remaining > 0) {
            if (lines.column >= wrap_width) {
                const target_indent = indent orelse return true;
                if (target_indent >= wrap_width) return true;
                try lines.wrap_newline(target_indent, wrap_prefix, wrap_prefix_style, wrap_bg);
            }
            const take = @min(remaining, wrap_width -| lines.column);
            if (take == 0) return true;
            try lines.put_spaces(take, style);
            remaining -= take;
        }
        return false;
    }

    fn put_run_segment_with_wrap(
        lines: *Lines,
        text: StyledText,
        indent: ?u16,
        wrap_prefix: []const u8,
        wrap_prefix_style: Style,
        wrap_bg: Color,
    ) !void {
        if (text.links.len == 0 and lines.active_link.len == 0 and
            cells.is_printable_ascii(text.bytes))
        {
            return lines.put_ascii_run_with_wrap(
                text.bytes,
                text.plain,
                text.styles,
                indent,
                wrap_prefix,
                wrap_prefix_style,
                wrap_bg,
            );
        }
        const wrap_width = lines.width -| lines.right_pad;
        var segmenter: cells.Segmenter = .{ .text = text.bytes, .method = lines.method };
        for (0..text.bytes.len) |_| {
            const offset = segmenter.position;
            const grapheme = segmenter.next() orelse break;
            const effective_indent = indent orelse 0;
            if (grapheme.width > wrap_width -| effective_indent) {
                if (indent == null) break;
                continue;
            }
            if (lines.column + grapheme.width > wrap_width) {
                const target_indent = indent orelse break;
                try lines.wrap_newline(target_indent, wrap_prefix, wrap_prefix_style, wrap_bg);
            }
            const style = if (text.styles.len == 0) text.plain else text.styles[offset];
            const url = text.link_at(offset);
            try lines.apply_link(url);
            try lines.put_grapheme(&grapheme, style);
        }
        if (lines.active_link.len > 0) try lines.apply_link("");
    }

    fn put_ascii_run_with_wrap(
        lines: *Lines,
        bytes: []const u8,
        plain: Style,
        styles: []const Style,
        indent: ?u16,
        wrap_prefix: []const u8,
        wrap_prefix_style: Style,
        wrap_bg: Color,
    ) !void {
        const arena = lines.output.allocator;
        const wrap_width = lines.width -| lines.right_pad;
        var pos: usize = 0;
        while (pos < bytes.len) {
            if (lines.column >= wrap_width) {
                const target_indent = indent orelse break;
                if (target_indent >= wrap_width) break;
                try lines.wrap_newline(target_indent, wrap_prefix, wrap_prefix_style, wrap_bg);
            }
            const avail: usize = wrap_width -| lines.column;
            if (avail == 0) break;
            const line_end = @min(bytes.len, pos + avail);
            try lines.cells.ensureUnusedCapacity(arena, line_end - pos);
            while (pos < line_end) {
                const style = if (styles.len == 0) plain else styles[pos];
                var run_end = pos + 1;
                if (styles.len == 0) {
                    run_end = line_end;
                } else {
                    while (run_end < line_end and styles[run_end].eql(style)) : (run_end += 1) {}
                }
                const chunk = bytes[pos..run_end];
                const plain_default = style.eql(.{});
                try lines.apply_style(style);
                try lines.output.writer.writeAll(chunk);
                for (chunk, 0..) |byte, offset| {
                    const x = lines.column + @as(u16, @intCast(offset));
                    if (byte == ' ') {
                        if (!plain_default) {
                            lines.cells.appendAssumeCapacity(.{
                                .x = x,
                                .codepoint = 0,
                                .width = 1,
                                .style = style,
                                .link = "",
                            });
                        }
                    } else {
                        lines.cells.appendAssumeCapacity(.{
                            .x = x,
                            .codepoint = byte,
                            .width = 1,
                            .style = style,
                            .link = "",
                        });
                    }
                }
                lines.column += @intCast(chunk.len);
                pos = run_end;
            }
        }
    }

    pub fn put_grapheme(
        lines: *Lines,
        grapheme: *const cells.Grapheme,
        style: Style,
    ) UsageError!void {
        const w = &lines.output.writer;
        try lines.apply_style(style);
        if (grapheme.too_long) {
            try w.splatByteAll(' ', grapheme.width);
        } else if (lines.method == .explicit and grapheme.first >= 0x80) {
            try w.print("\x1b]66;w={d};{s}\x1b\\", .{ grapheme.width, grapheme.slice() });
        } else {
            try w.writeAll(grapheme.slice());
        }
        try lines.record_grapheme(lines.column, grapheme, style);
        lines.column += grapheme.width;
    }

    fn text_newline(lines: *Lines, indent: u16) !void {
        try lines.newline();
        if (indent > 0) {
            try lines.output.writer.splatByteAll(' ', indent);
            lines.column = indent;
        }
    }

    fn wrap_newline(
        lines: *Lines,
        indent: u16,
        prefix: []const u8,
        prefix_style: Style,
        bg: Color,
    ) UsageError!void {
        try lines.fill_row(bg);
        if (prefix.len > 0) {
            var seg: cells.Segmenter = .{ .text = prefix, .method = lines.method };
            for (0..prefix.len) |_| {
                const g = seg.next() orelse break;
                if (lines.column + g.width > lines.width) break;
                try lines.put_grapheme(&g, prefix_style);
            }
        }
        if (lines.column < indent) {
            try lines.put_spaces(indent - lines.column, .{ .bg = bg });
        }
    }

    fn measure(lines: *const Lines, text: []const u8) u16 {
        if (std.mem.findScalar(u8, text, '\t') == null) {
            return @intCast(cells.display_width_capped(text, lines.method, lines.width));
        }
        var total: u32 = 0;
        var first = true;
        var parts = std.mem.splitScalar(u8, text, '\t');
        while (parts.next()) |part| {
            if (!first) {
                total += TAB_COLUMNS;
                if (total >= lines.width) return lines.width;
            }
            first = false;
            if (part.len > 0) {
                const cap = lines.width - total;
                total += cells.display_width_capped(part, lines.method, cap);
                if (total >= lines.width) return lines.width;
            }
        }
        return @intCast(total);
    }
    fn put_words(lines: *Lines, text: StyledText, indent: u16) !void {
        try lines.put_words_styled(text, indent, "", .{}, .default);
    }

    fn put_words_styled(
        lines: *Lines,
        text: StyledText,
        indent: u16,
        wrap_prefix: []const u8,
        wrap_prefix_style: Style,
        wrap_bg: Color,
    ) !void {
        const wrap_width = lines.width -| lines.right_pad;
        assert(indent <= wrap_width);
        assert(text.styles.len == 0 or text.styles.len == text.bytes.len);
        var end: usize = 0;
        for (0..text.bytes.len) |_| {
            const rest = text.bytes[end..];
            const word = std.mem.trimStart(u8, rest, " \t");
            if (word.len == 0) break;
            const start = text.bytes.len - word.len;
            const stop = start + (std.mem.findAny(u8, word, " \t") orelse word.len);
            const word_width = lines.measure(text.bytes[start..stop]);
            const spaces_width = lines.measure(text.bytes[end..start]);
            if (spaces_width + word_width > wrap_width -| lines.column) {
                if (lines.column > indent) {
                    try lines.wrap_newline(indent, wrap_prefix, wrap_prefix_style, wrap_bg);
                }
            } else {
                try lines.put_run_with_wrap(
                    text.slice(end, start),
                    null,
                    wrap_prefix,
                    wrap_prefix_style,
                    wrap_bg,
                );
            }
            try lines.put_run_with_wrap(
                text.slice(start, stop),
                indent,
                wrap_prefix,
                wrap_prefix_style,
                wrap_bg,
            );
            end = stop;
        }
    }

    fn style_text(lines: *Lines, bytes: []const u8, plain: Style) !StyledText {
        const arena = lines.output.allocator;
        lines.text_bytes.clearRetainingCapacity();
        lines.text_styles.clearRetainingCapacity();
        lines.text_links.clearRetainingCapacity();
        var parts = markdown.Inline.init(bytes);
        for (0..bytes.len) |_| {
            const part = parts.next() orelse break;
            var mods = plain.mods;
            const style: Style = switch (part.kind) {
                .bold => blk: {
                    mods.bold = true;
                    break :blk .{ .fg = lines.palette.strong, .bg = plain.bg, .mods = mods };
                },
                .italic => blk: {
                    mods.italic = true;
                    break :blk .{ .fg = plain.fg, .bg = plain.bg, .mods = mods };
                },
                .strike => blk: {
                    mods.strike = true;
                    break :blk .{ .fg = lines.palette.muted, .bg = plain.bg, .mods = mods };
                },
                .code, .path => .{ .fg = lines.palette.inline_code, .bg = plain.bg, .mods = mods },
                .link => blk: {
                    mods.underline = .single;
                    break :blk .{ .fg = lines.palette.accent, .bg = plain.bg, .mods = mods };
                },
                .text => plain,
            };
            const span = parts.bytes(part);
            const link_start: u32 = @intCast(lines.text_bytes.items.len);
            try lines.text_bytes.appendSlice(arena, span);
            try lines.text_styles.appendNTimes(arena, style, span.len);
            if (part.kind == .link) {
                const url = parts.url(part);
                if (url.len > 0) {
                    try lines.text_links.append(arena, .{
                        .start = link_start,
                        .end = @intCast(lines.text_bytes.items.len),
                        .url = url,
                    });
                }
            }
        }
        return .{
            .bytes = lines.text_bytes.items,
            .plain = plain,
            .styles = lines.text_styles.items,
            .links = lines.text_links.items,
        };
    }

    fn put_highlighted_slice(
        lines: *Lines,
        slice: []const u8,
        base_offset: u32,
        spans: []const timeline.CodeSpan,
        bg: Color,
        fallback_fg: Color,
    ) !void {
        if (std.mem.findScalar(u8, slice, '\t') == null) {
            return lines.put_highlighted_segment(slice, base_offset, spans, bg, fallback_fg);
        }
        var seg_offset = base_offset;
        var first = true;
        var parts = std.mem.splitScalar(u8, slice, '\t');
        while (parts.next()) |part| {
            if (!first) {
                if (lines.column >= lines.width) break;
                try lines.put_spaces(TAB_COLUMNS, .{ .bg = bg });
                seg_offset += 1;
            }
            first = false;
            if (part.len > 0) {
                if (lines.column >= lines.width) break;
                try lines.put_highlighted_segment(part, seg_offset, spans, bg, fallback_fg);
                seg_offset += @intCast(part.len);
            }
        }
    }

    fn put_highlighted_segment(
        lines: *Lines,
        slice: []const u8,
        base_offset: u32,
        spans: []const timeline.CodeSpan,
        bg: Color,
        fallback_fg: Color,
    ) !void {
        var span_idx = first_span_at(spans, base_offset);
        if (lines.active_link.len == 0 and cells.is_printable_ascii(slice)) {
            const avail: usize = lines.width -| lines.column;
            const take = @min(slice.len, avail);
            if (take == 0) return;
            const arena = lines.output.allocator;
            try lines.cells.ensureUnusedCapacity(arena, take);
            var pos: usize = 0;
            while (pos < take) {
                const abs_off: u32 = base_offset + @as(u32, @intCast(pos));
                while (span_idx < spans.len and
                    spans[span_idx].start + spans[span_idx].len <= abs_off)
                {
                    span_idx += 1;
                }
                const in_span = span_idx < spans.len and
                    abs_off >= spans[span_idx].start and
                    abs_off < spans[span_idx].start + spans[span_idx].len;
                const fg = if (in_span)
                    lines.palette.code.get(spans[span_idx].role)
                else
                    fallback_fg;
                const run_limit: usize = if (in_span) blk: {
                    const span_end = spans[span_idx].start + spans[span_idx].len - base_offset;
                    break :blk @min(take, @as(usize, span_end));
                } else if (span_idx < spans.len and spans[span_idx].start > base_offset)
                    @min(take, @as(usize, spans[span_idx].start - base_offset))
                else
                    take;
                const run_end = @max(pos + 1, run_limit);
                const chunk = slice[pos..run_end];
                const style: Style = .{ .fg = fg, .bg = bg };
                const plain_default = style.eql(.{});
                try lines.apply_style(style);
                try lines.output.writer.writeAll(chunk);
                for (chunk, 0..) |byte, offset| {
                    const x = lines.column + @as(u16, @intCast(offset));
                    if (byte == ' ') {
                        if (!plain_default) {
                            lines.cells.appendAssumeCapacity(.{
                                .x = x,
                                .codepoint = 0,
                                .width = 1,
                                .style = style,
                                .link = "",
                            });
                        }
                    } else {
                        lines.cells.appendAssumeCapacity(.{
                            .x = x,
                            .codepoint = byte,
                            .width = 1,
                            .style = style,
                            .link = "",
                        });
                    }
                }
                lines.column += @intCast(chunk.len);
                pos = run_end;
            }
            return;
        }
        var segmenter: cells.Segmenter = .{ .text = slice, .method = lines.method };
        for (0..slice.len) |_| {
            const local_off = segmenter.position;
            const grapheme = segmenter.next() orelse break;
            if (lines.column + grapheme.width > lines.width) break;
            const abs_off: u32 = base_offset + @as(u32, @intCast(local_off));
            while (span_idx < spans.len and
                spans[span_idx].start + spans[span_idx].len <= abs_off)
            {
                span_idx += 1;
            }
            const fg = if (span_idx < spans.len and
                abs_off >= spans[span_idx].start and
                abs_off < spans[span_idx].start + spans[span_idx].len)
                lines.palette.code.get(spans[span_idx].role)
            else
                fallback_fg;
            try lines.put_grapheme(&grapheme, .{ .fg = fg, .bg = bg });
        }
    }

    fn put_text(lines: *Lines, text: []const u8, styled: bool, plain: Style, indent: u16) !void {
        var content = markdown.Lines.init(text, styled);
        var first = true;
        for (0..text.len) |_| {
            const line = content.next() orelse break;
            if (line.kind == .fence) continue;
            if (!first) try lines.text_newline(indent);
            first = false;
            const bytes = content.bytes(line);
            const display = if (styled)
                try lines.style_text(bytes, plain)
            else
                StyledText{ .bytes = bytes, .plain = plain };
            try lines.put_words(display, indent);
        }
    }
};

fn first_span_at(spans: []const timeline.CodeSpan, offset: u32) usize {
    var lo: usize = 0;
    var hi: usize = spans.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (spans[mid].start + spans[mid].len <= offset) {
            lo = mid + 1;
        } else {
            hi = mid;
        }
    }
    return lo;
}

/// Layout parameters that invalidate cached immutable chat rows when changed.
pub const CacheContext = struct {
    session_serial: u32 = 0,
    width: u16 = 0,
    method: cells.WidthMethod = .wcwidth,
    depth: diff.Depth = .truecolor,
    theme_preset: theme.Preset = .targino,
    tools_expanded: bool = false,
    script_wrap: bool = false,
    scripts_full: bool = false,
    thinking_shown: bool = false,
    subagent_session_hash: u64 = 0,
    subagent_session_len: u8 = 0,
    image_look: graphics.Look = .{},

    pub fn eql(a: CacheContext, b: CacheContext) bool {
        return std.meta.eql(a, b);
    }
};

const CachedCell = struct {
    x: u16,
    codepoint: u21 = 0,
    width: u2 = 1,
    text_start: u32,
    text_len: u8,
    style: Style,
    link_start: u32,
    link_len: u16,
};

const CachedLine = struct {
    end: u32,
    cells_end: u32,
};

const CachedRow = struct {
    valid: bool = false,
    item: u32 = 0,
    fingerprint: u64 = 0,
    output_start: u32 = 0,
    output_len: u32 = 0,
    lines_start: u32 = 0,
    lines_len: u32 = 0,
    cells_start: u32 = 0,
    cells_len: u32 = 0,
    cell_text_start: u32 = 0,
    cell_text_len: u32 = 0,
};

/// Bounded cache of rendered immutable timeline rows so redrawing unchanged viewport lines skips
/// re-measuring and re-formatting markdown, syntax highlights, diffs, and graphemes.
pub const RowCache = struct {
    pub const SLOTS = 256;
    const BYTES_MAX: usize = 2 << 20;
    context: CacheContext = .{},
    initialized: bool = false,
    slots: [SLOTS]CachedRow = @splat(.{}),
    output: std.ArrayList(u8) = .empty,
    lines: std.ArrayList(CachedLine) = .empty,
    cells: std.ArrayList(CachedCell) = .empty,
    cell_text: std.ArrayList(u8) = .empty,
    link_bytes: std.ArrayList(u8) = .empty,
    hits: u64 = 0,
    misses: u64 = 0,
    invalidations: u64 = 0,

    pub fn deinit(cache: *RowCache, gpa: Allocator) void {
        cache.output.deinit(gpa);
        cache.lines.deinit(gpa);
        cache.cells.deinit(gpa);
        cache.cell_text.deinit(gpa);
        cache.link_bytes.deinit(gpa);
        cache.* = .{};
    }

    pub fn clear(cache: *RowCache) void {
        cache.slots = @splat(.{});
        cache.output.clearRetainingCapacity();
        cache.lines.clearRetainingCapacity();
        cache.cells.clearRetainingCapacity();
        cache.cell_text.clearRetainingCapacity();
        cache.link_bytes.clearRetainingCapacity();
    }

    pub fn sync_context(cache: *RowCache, ctx: CacheContext) void {
        if (!cache.initialized) {
            cache.context = ctx;
            cache.initialized = true;
            return;
        }
        if (!cache.context.eql(ctx)) {
            cache.clear();
            cache.context = ctx;
            cache.invalidations += 1;
        }
    }

    fn lookup(cache: *const RowCache, item: u32, fingerprint: u64) ?*const CachedRow {
        const slot = &cache.slots[item % SLOTS];
        if (slot.valid and slot.item == item and slot.fingerprint == fingerprint) return slot;
        return null;
    }

    fn store(
        cache: *RowCache,
        gpa: Allocator,
        item: u32,
        fingerprint: u64,
        src: *const Lines,
    ) Allocator.Error!void {
        const out_bytes = src.output.writer.buffered();
        const used = cache.output.items.len + cache.cell_text.items.len +
            cache.link_bytes.items.len;
        if (used + out_bytes.len + src.cell_text.items.len > BYTES_MAX) {
            cache.clear();
            cache.invalidations += 1;
        }
        if (out_bytes.len + src.cell_text.items.len > BYTES_MAX) return;
        const output_start: u32 = @intCast(cache.output.items.len);
        const lines_start: u32 = @intCast(cache.lines.items.len);
        const cells_start: u32 = @intCast(cache.cells.items.len);
        const cell_text_start: u32 = @intCast(cache.cell_text.items.len);
        try cache.output.appendSlice(gpa, out_bytes);
        try cache.cell_text.appendSlice(gpa, src.cell_text.items);
        for (src.lines.items) |line| {
            try cache.lines.append(gpa, .{ .end = line.end, .cells_end = line.cells_end });
        }
        for (src.cells.items) |cell| {
            var link_start: u32 = 0;
            var link_len: u16 = 0;
            if (cell.link.len > 0 and cell.link.len <= std.math.maxInt(u16)) {
                link_start = @intCast(cache.link_bytes.items.len);
                link_len = @intCast(cell.link.len);
                try cache.link_bytes.appendSlice(gpa, cell.link);
            }
            try cache.cells.append(gpa, .{
                .x = cell.x,
                .codepoint = cell.codepoint,
                .width = cell.width,
                .text_start = cell.text_start,
                .text_len = cell.text_len,
                .style = cell.style,
                .link_start = link_start,
                .link_len = link_len,
            });
        }
        cache.slots[item % SLOTS] = .{
            .valid = true,
            .item = item,
            .fingerprint = fingerprint,
            .output_start = output_start,
            .output_len = @intCast(out_bytes.len),
            .lines_start = lines_start,
            .lines_len = @intCast(src.lines.items.len),
            .cells_start = cells_start,
            .cells_len = @intCast(src.cells.items.len),
            .cell_text_start = cell_text_start,
            .cell_text_len = @intCast(src.cell_text.items.len),
        };
    }

    fn emit(cache: *const RowCache, entry: *const CachedRow, dst: *Lines, item: u32) !void {
        const arena = dst.output.allocator;
        const base_out: u32 = @intCast(dst.output.writer.end);
        const base_cells: u32 = @intCast(dst.cells.items.len);
        const base_text: u32 = @intCast(dst.cell_text.items.len);
        const out_slice = cache.output.items[entry.output_start..][0..entry.output_len];
        try dst.output.writer.writeAll(out_slice);
        const text_slice = cache.cell_text.items[entry.cell_text_start..][0..entry.cell_text_len];
        try dst.cell_text.appendSlice(arena, text_slice);
        const cached_cells = cache.cells.items[entry.cells_start..][0..entry.cells_len];
        try dst.cells.ensureUnusedCapacity(arena, cached_cells.len);
        for (cached_cells) |cell| {
            const link = if (cell.link_len > 0)
                cache.link_bytes.items[cell.link_start..][0..cell.link_len]
            else
                "";
            dst.cells.appendAssumeCapacity(.{
                .x = cell.x,
                .codepoint = cell.codepoint,
                .width = cell.width,
                .text_start = base_text + cell.text_start,
                .text_len = cell.text_len,
                .style = cell.style,
                .link = link,
            });
        }
        const cached_lines = cache.lines.items[entry.lines_start..][0..entry.lines_len];
        try dst.lines.ensureUnusedCapacity(arena, cached_lines.len);
        for (cached_lines, 0..) |line, part| {
            dst.lines.appendAssumeCapacity(.{
                .end = base_out + line.end,
                .cells_end = base_cells + line.cells_end,
                .key = .{ .item = item, .part = @intCast(part) },
            });
        }
        dst.key = .{ .item = item, .part = entry.lines_len };
        dst.column = 0;
        dst.style = .{};
        dst.last_raw_style = .{};
        dst.active_link = "";
    }
};

const ChatCacheKey = struct {
    source_ptr: usize = 0,
    timeline_revision: u32 = 0,
    session_serial: u32 = 0,
    width: u16 = 0,
    method: cells.WidthMethod = .wcwidth,
    depth: diff.Depth = .truecolor,
    theme_preset: theme.Preset = .targino,
    tools_expanded: bool = false,
    script_wrap: bool = false,
    scripts_full: bool = false,
    thinking_shown: bool = false,
    subagent_session_hash: u64 = 0,
    subagent_session_len: u8 = 0,
    image_look: graphics.Look = .{},
    loading_session: bool = false,
    turn_running: bool = false,
    notice_hash: u64 = 0,
    notice_len: usize = 0,
    request_hash: u64 = 0,
};

/// Whole-chat laid-out snapshot retained across frames when the timeline and layout inputs are
/// unchanged (e.g. while typing in the composer or ticking the busy spinner).
const ChatCache = struct {
    valid: bool = false,
    key: ChatCacheKey = .{},
    timer_now_s: i64 = 0,
    has_live_timer: bool = false,
    stable_end: u32 = 0,
    reached_first: bool = false,
    covered_start: u32 = 0,
    wanted_covered: u32 = 0,
    spool_all_covered: bool = false,
    method: cells.WidthMethod = .wcwidth,
    output: std.ArrayList(u8) = .empty,
    lines: std.ArrayList(Line) = .empty,
    cells: std.ArrayList(CachedCell) = .empty,
    cell_text: std.ArrayList(u8) = .empty,
    link_bytes: std.ArrayList(u8) = .empty,
    hits: u64 = 0,
    misses: u64 = 0,

    fn deinit(cache: *ChatCache, gpa: Allocator) void {
        cache.output.deinit(gpa);
        cache.lines.deinit(gpa);
        cache.cells.deinit(gpa);
        cache.cell_text.deinit(gpa);
        cache.link_bytes.deinit(gpa);
        cache.* = .{};
    }

    fn matches(
        cache: *const ChatCache,
        key: ChatCacheKey,
        now_s: i64,
        wanted: u32,
        spool_from: Spool,
    ) bool {
        if (!cache.valid) return false;
        if (!std.meta.eql(cache.key, key)) return false;
        if (cache.has_live_timer and cache.timer_now_s != now_s) return false;
        if (!cache.reached_first and wanted > cache.wanted_covered) return false;
        return switch (spool_from) {
            .off => true,
            .all => cache.spool_all_covered or cache.reached_first,
            .after => |after_key| cache.reached_first or
                cache.covered_start <= after_key.item or
                cache.lines.items.len >= wanted + SCROLLBACK_LINES_MAX,
        };
    }

    fn capture(
        cache: *ChatCache,
        gpa: Allocator,
        src: *const Lines,
        key: ChatCacheKey,
        now_s: i64,
        meta: LayoutMeta,
        wanted: u32,
        spool_from: Spool,
    ) Allocator.Error!void {
        cache.output.clearRetainingCapacity();
        cache.lines.clearRetainingCapacity();
        cache.cells.clearRetainingCapacity();
        cache.cell_text.clearRetainingCapacity();
        cache.link_bytes.clearRetainingCapacity();
        const out_bytes = src.output.writer.buffered();
        try cache.output.appendSlice(gpa, out_bytes);
        try cache.lines.appendSlice(gpa, src.lines.items);
        try cache.cell_text.appendSlice(gpa, src.cell_text.items);
        try cache.cells.ensureTotalCapacity(gpa, src.cells.items.len);
        for (src.cells.items) |cell| {
            var link_start: u32 = 0;
            var link_len: u16 = 0;
            if (cell.link.len > 0 and cell.link.len <= std.math.maxInt(u16)) {
                link_start = @intCast(cache.link_bytes.items.len);
                link_len = @intCast(cell.link.len);
                try cache.link_bytes.appendSlice(gpa, cell.link);
            }
            cache.cells.appendAssumeCapacity(.{
                .x = cell.x,
                .codepoint = cell.codepoint,
                .width = cell.width,
                .text_start = cell.text_start,
                .text_len = cell.text_len,
                .style = cell.style,
                .link_start = link_start,
                .link_len = link_len,
            });
        }
        cache.valid = true;
        cache.key = key;
        cache.timer_now_s = now_s;
        cache.has_live_timer = meta.has_live_timer;
        cache.stable_end = meta.stable_end;
        cache.reached_first = meta.reached_first;
        cache.covered_start = meta.covered_start;
        cache.wanted_covered = wanted;
        cache.spool_all_covered = spool_from == .all;
        cache.method = src.method;
    }

    fn row_text(cache: *const ChatCache, index: usize) []const u8 {
        const start = if (index > 0) cache.lines.items[index - 1].end else 0;
        return cache.output.items[start..cache.lines.items[index].end];
    }
};

const LayoutMeta = struct {
    stable_end: u32 = 0,
    has_live_timer: bool = false,
    reached_first: bool = false,
    covered_start: u32 = 0,
};

/// Single-pass adjacency list mapping parent codemode rows to their nested child tool rows.
const ChildIndex = struct {
    const NONE = std.math.maxInt(u32);

    first: u32 = 0,
    count: u32 = 0,
    head: []u32 = &.{},
    next: []u32 = &.{},
    newest_script: u32 = NONE,

    fn build(
        arena: Allocator,
        source: *const timeline.Timeline,
        first: u32,
        count: u32,
    ) Allocator.Error!ChildIndex {
        const len = count - first;
        if (len == 0) return .{ .first = first, .count = count };
        const head = try arena.alloc(u32, len);
        const tail = try arena.alloc(u32, len);
        const next = try arena.alloc(u32, len);
        @memset(head, NONE);
        @memset(tail, NONE);
        @memset(next, NONE);
        var newest_script: u32 = NONE;
        for (first..count) |idx| {
            const row = source.row(@intCast(idx));
            if (row.kind != .tool_call or row.detail != .tool) continue;
            if (is_script_row(row) and !nested_child(row, first)) newest_script = @intCast(idx);
            const parent = row.detail.tool.parent.get() orelse continue;
            if (parent < first or parent >= count or parent == idx) continue;
            const p_slot = parent - first;
            const c_slot = idx - first;
            if (head[p_slot] == NONE) {
                head[p_slot] = @intCast(idx);
            } else {
                next[tail[p_slot] - first] = @intCast(idx);
            }
            tail[p_slot] = @intCast(idx);
            next[c_slot] = NONE;
        }
        return .{
            .first = first,
            .count = count,
            .head = head,
            .next = next,
            .newest_script = newest_script,
        };
    }

    fn first_child(index: *const ChildIndex, parent: u32) u32 {
        if (parent < index.first or parent >= index.count or index.head.len == 0) return NONE;
        return index.head[parent - index.first];
    }

    fn next_child(index: *const ChildIndex, child: u32) u32 {
        if (child < index.first or child >= index.count or index.next.len == 0) return NONE;
        return index.next[child - index.first];
    }
};

/// Arena-backed per-frame staging buffer so uncached (e.g. streaming/running) rows rendered in
/// the backward measure pass are emitted directly in the forward pass without laying out twice.
const FrameStaging = struct {
    entries: std.ArrayList(CachedRow) = .empty,
    output: std.ArrayList(u8) = .empty,
    lines: std.ArrayList(CachedLine) = .empty,
    cells: std.ArrayList(LineCell) = .empty,
    cell_text: std.ArrayList(u8) = .empty,

    fn store(
        staging: *FrameStaging,
        arena: Allocator,
        item: u32,
        src: *const Lines,
    ) Allocator.Error!void {
        const out_bytes = src.output.writer.buffered();
        const output_start: u32 = @intCast(staging.output.items.len);
        const lines_start: u32 = @intCast(staging.lines.items.len);
        const cells_start: u32 = @intCast(staging.cells.items.len);
        const cell_text_start: u32 = @intCast(staging.cell_text.items.len);
        try staging.output.appendSlice(arena, out_bytes);
        try staging.cell_text.appendSlice(arena, src.cell_text.items);
        try staging.cells.appendSlice(arena, src.cells.items);
        try staging.lines.ensureUnusedCapacity(arena, src.lines.items.len);
        for (src.lines.items) |line| {
            staging.lines.appendAssumeCapacity(.{ .end = line.end, .cells_end = line.cells_end });
        }
        try staging.entries.append(arena, .{
            .valid = true,
            .item = item,
            .output_start = output_start,
            .output_len = @intCast(out_bytes.len),
            .lines_start = lines_start,
            .lines_len = @intCast(src.lines.items.len),
            .cells_start = cells_start,
            .cells_len = @intCast(src.cells.items.len),
            .cell_text_start = cell_text_start,
            .cell_text_len = @intCast(src.cell_text.items.len),
        });
    }

    fn find(staging: *const FrameStaging, item: u32) ?*const CachedRow {
        for (staging.entries.items) |*entry| {
            if (entry.item == item) return entry;
        }
        return null;
    }

    fn emit(staging: *const FrameStaging, entry: *const CachedRow, dst: *Lines, item: u32) !void {
        const arena = dst.output.allocator;
        const base_out: u32 = @intCast(dst.output.writer.end);
        const base_cells: u32 = @intCast(dst.cells.items.len);
        const base_text: u32 = @intCast(dst.cell_text.items.len);
        const out_slice = staging.output.items[entry.output_start..][0..entry.output_len];
        try dst.output.writer.writeAll(out_slice);
        const text_slice = staging.cell_text.items[entry.cell_text_start..][0..entry.cell_text_len];
        try dst.cell_text.appendSlice(arena, text_slice);
        const staged_cells = staging.cells.items[entry.cells_start..][0..entry.cells_len];
        try dst.cells.ensureUnusedCapacity(arena, staged_cells.len);
        for (staged_cells) |cell| {
            dst.cells.appendAssumeCapacity(.{
                .x = cell.x,
                .codepoint = cell.codepoint,
                .width = cell.width,
                .text_start = base_text + cell.text_start,
                .text_len = cell.text_len,
                .style = cell.style,
                .link = cell.link,
            });
        }
        const staged_lines = staging.lines.items[entry.lines_start..][0..entry.lines_len];
        try dst.lines.ensureUnusedCapacity(arena, staged_lines.len);
        for (staged_lines, 0..) |line, part| {
            dst.lines.appendAssumeCapacity(.{
                .end = base_out + line.end,
                .cells_end = base_cells + line.cells_end,
                .key = .{ .item = item, .part = @intCast(part) },
            });
        }
        dst.key = .{ .item = item, .part = entry.lines_len };
        dst.column = 0;
        dst.style = .{};
        dst.last_raw_style = .{};
        dst.active_link = "";
    }
};

exported: ?Key = null,
session_serial: u32 = 0,
row_cache: RowCache = .{},
chat_cache: ChatCache = .{},
scripts: ScriptCache = .{},
images: graphics = .{},

pub fn deinit(screen: *Screen, gpa: Allocator) void {
    screen.scripts.deinit(gpa);
    screen.images.deinit(gpa);
    screen.row_cache.deinit(gpa);
    screen.chat_cache.deinit(gpa);
}

/// The layouts of the scripts that were drawn last. A card of a running call is drawn again at
/// each tick; its script is formatted again only when the source or its colors change.
pub const ScriptCache = struct {
    const SLOTS = 8;
    slots: [SLOTS]?lua_format.Script = @splat(null),
    formatted: u64 = 0,

    fn deinit(cache: *ScriptCache, gpa: Allocator) void {
        for (&cache.slots) |*slot| if (slot.*) |*script| script.deinit(gpa);
        cache.* = .{};
    }

    /// The layout of the script of `row`; valid until the next call.
    fn get(
        cache: *ScriptCache,
        gpa: Allocator,
        row: timeline.RowView,
    ) Allocator.Error!*const lua_format.Script {
        const slot = &cache.slots[row.index % SLOTS];
        const source = script_card.source_of(row);
        const key = lua_format.Script.key_of(source, row.block_code);
        if (slot.*) |*held| {
            if (held.key == key) return held;
        }
        const script: lua_format.Script = try .init(gpa, source, row.block_code);
        if (slot.*) |*held| held.deinit(gpa);
        slot.* = script;
        cache.formatted += 1;
        return &slot.*.?;
    }
};

fn row_bytes(row: timeline.RowView) usize {
    return @min(row.body.len, BODY_BYTES_MAX) + @min(row.extra.len, BODY_BYTES_MAX) + 512;
}

/// Computes an O(1) revision fingerprint for `row` (and its nested tool children / reasoning
/// duration). Returns null when the row or any nested child is live (`running` / `pending`).
fn row_cache_fingerprint(
    source: *const timeline.Timeline,
    row: timeline.RowView,
    count: u32,
    children: *const ChildIndex,
) ?u64 {
    if (row.state == .running or row.state == .pending) return null;
    var h = std.hash.Wyhash.init(0);
    h.update(std.mem.asBytes(&row.index));
    const rev = source.row_revision(row.index);
    h.update(std.mem.asBytes(&rev));
    const kind = @backingInt(row.kind);
    h.update(std.mem.asBytes(&kind));
    if (row.kind == .reasoning) {
        const dur = thought_seconds(source, row.index, count) orelse -1;
        h.update(std.mem.asBytes(&dur));
    } else if (row.kind == .tool_call) {
        // The newest script has the row of the key hints.
        const is_newest = row.index == children.newest_script;
        h.update(std.mem.asBytes(&is_newest));
        var cur = children.first_child(row.index);
        while (cur != ChildIndex.NONE) : (cur = children.next_child(cur)) {
            const child = source.row(cur);
            if (child.state == .running or child.state == .pending) return null;
            h.update(std.mem.asBytes(&cur));
            const child_rev = source.row_revision(cur);
            h.update(std.mem.asBytes(&child_rev));
        }
    }
    return h.final();
}

/// A tool call drawn inside its parent's card.
fn nested_child(row: timeline.RowView, first: u32) bool {
    if (row.kind != .tool_call or row.detail != .tool) return false;
    const parent_index = row.detail.tool.parent.get() orelse return false;
    return parent_index >= first;
}

const SubagentKey = struct { hash: u64, len: u8 };

fn subagent_cache_key(app: *const App) SubagentKey {
    const id = app.subagents.shown_session();
    if (id.len == 0) return .{ .hash = 0, .len = 0 };
    return .{
        .hash = std.hash.Wyhash.hash(0, id),
        .len = @intCast(@min(id.len, std.math.maxInt(u8))),
    };
}

/// A script card. A blank row separates the rows of the chat, but closed script cards of one line
/// make a list with no blank rows between them.
fn is_script_row(row: timeline.RowView) bool {
    return row.kind == .tool_call and row.detail == .tool and row.detail.tool.verb == .codemode;
}

/// Lays out the last rows: `lines_wanted` lines at least, and the lines `spool` may still
/// send to the scrollback. Returns the first row that may still change.
fn layout_chat(
    screen: *Screen,
    lines: *Lines,
    app: *const App,
    now_s: i64,
    lines_wanted: u32,
    spool_from: Spool,
) !LayoutMeta {
    const source = app.chat_timeline();
    const count = source.row_count();
    var first = count;
    var bytes: usize = 0;
    for (0..@min(count, CHAT_ITEMS_MAX)) |_| {
        bytes += row_bytes(source.row(first - 1));
        if (bytes > CHAT_BYTES_MAX) break;
        first -= 1;
    }
    const arena = lines.output.allocator;
    const children = try ChildIndex.build(arena, source, first, count);
    var stable_end = count;
    var has_live_timer = false;
    for (first..count) |index| {
        const row = source.row(@intCast(index));
        if (row.state == .running or row.state == .pending) {
            stable_end = @min(stable_end, row.index);
            if (row.kind == .tool_call or (row.kind == .reasoning and row.index + 1 >= count)) {
                has_live_timer = true;
            }
        }
    }
    const sub_key = subagent_cache_key(app);
    screen.row_cache.sync_context(.{
        .session_serial = app.session_serial,
        .width = lines.width,
        .method = lines.method,
        .depth = lines.depth,
        .theme_preset = app.theme_preset,
        .tools_expanded = app.tools_expanded,
        .script_wrap = app.script_wrap,
        .scripts_full = app.scripts_full,
        .thinking_shown = app.thinking_shown,
        .subagent_session_hash = sub_key.hash,
        .subagent_session_len = sub_key.len,
        .image_look = screen.images.look(),
    });
    const now_ms = now_s * 1000;
    // Measure the rows from the end: the rows above the start would not show.
    var measure = Lines.init(arena, lines.width, lines.method, lines.depth, lines.palette);
    lines.images = &screen.images;
    measure.images = &screen.images;
    var staging: FrameStaging = .{};
    const lines_max = lines_wanted +| SCROLLBACK_LINES_MAX;
    var start = count;
    var measured: u32 = 0;
    var next_is_script: ?bool = null;
    while (start > first) {
        if (measured >= lines_wanted) {
            const more = switch (spool_from) {
                .off => false,
                .all => measured < lines_max,
                .after => |key| measured < lines_max and start - 1 >= key.item,
            };
            if (!more) break;
        }
        start -= 1;
        const row = source.row(start);
        if (nested_child(row, first)) continue;
        const fp = row_cache_fingerprint(source, row, count, &children);
        var row_lines: u32 = 0;
        var cache_hit = false;
        if (fp) |fingerprint| {
            if (screen.row_cache.lookup(row.index, fingerprint)) |cached| {
                row_lines = cached.lines_len;
                cache_hit = true;
            }
        }
        if (!cache_hit) {
            measure.reset();
            measure.key = .{ .item = row.index, .part = 0 };
            const scripts = &screen.scripts;
            try draw_row(&measure, app, source, row, count, now_s, now_ms, &children, scripts);
            var stored_in_cache = false;
            if (fp) |fingerprint| {
                try screen.row_cache.store(app.gpa, row.index, fingerprint, &measure);
                stored_in_cache = screen.row_cache.lookup(row.index, fingerprint) != null;
            }
            if (!stored_in_cache) {
                try staging.store(arena, row.index, &measure);
            }
            row_lines = @intCast(measure.lines.items.len);
        }
        if (row_lines > 0) {
            const is_script = row_lines == 1 and is_script_row(row);
            if (next_is_script) |next| {
                if (!(is_script and next)) measured += 1;
            }
            measured += row_lines;
            next_is_script = is_script;
        }
    }
    var prev_kind: ?wire.ItemKind = null;
    var prev_is_script = false;
    var prev_item: u32 = 0;
    var prev_parts: u32 = 0;
    for (start..count) |index| {
        const row = source.row(@intCast(index));
        if (nested_child(row, first)) continue;
        var staged_opt = staging.find(row.index);
        const fp = if (staged_opt == null)
            row_cache_fingerprint(source, row, count, &children)
        else
            null;
        const cached_opt = if (fp) |fingerprint|
            screen.row_cache.lookup(row.index, fingerprint)
        else
            null;
        if (staged_opt == null and cached_opt == null) {
            // The cache dropped the row after the pass above. The gap needs its height first.
            measure.reset();
            measure.key = .{ .item = row.index, .part = 0 };
            const scripts = &screen.scripts;
            try draw_row(&measure, app, source, row, count, now_s, now_ms, &children, scripts);
            try staging.store(arena, row.index, &measure);
            staged_opt = staging.find(row.index);
        }
        const row_lines = if (staged_opt) |staged| staged.lines_len else cached_opt.?.lines_len;
        const is_script = row_lines == 1 and is_script_row(row);
        if (row_lines > 0) {
            if (prev_kind != null) {
                if (!(is_script and prev_is_script)) {
                    lines.key = .{ .item = prev_item, .part = prev_parts };
                    try lines.newline();
                    prev_parts += 1;
                }
            }
        }
        const before_len = lines.lines.items.len;
        if (staged_opt) |staged| {
            try staging.emit(staged, lines, row.index);
            screen.row_cache.misses += 1;
        } else if (cached_opt) |cached| {
            try screen.row_cache.emit(cached, lines, row.index);
            screen.row_cache.hits += 1;
        }
        const emitted = lines.lines.items.len - before_len;
        if (emitted > 0) {
            prev_kind = row.kind;
            prev_is_script = is_script;
            prev_item = row.index;
            prev_parts = @intCast(emitted);
        }
    }
    const failed_last = prev_kind == .agent_message and source.row(prev_item).state == .failed;
    const own_chat = source == &app.timeline;
    if (failed_last and own_chat and source.turn_status != .running) {
        lines.key = .{ .item = count, .part = 0 };
        if (lines.width > 4) try lines.put_spaces(2, .{});
        try lines.put(SEND_AGAIN_LINE, lines.s_dim(), false);
        try lines.newline();
    }
    if (app.loading_session()) {
        if (lines.lines.items.len > 0) {
            lines.key = .{ .item = prev_item, .part = prev_parts };
            try lines.newline();
            prev_parts += 1;
        }
        lines.key = .{ .item = count, .part = 0 };
        if (lines.width > 4) try lines.put_spaces(2, .{});
        try lines.put(LOADING_LINE, lines.s_dim(), false);
        try lines.newline();
    }
    if (app.notice().len > 0) {
        if (lines.lines.items.len > 0) {
            lines.key = .{ .item = count, .part = 1 };
            try lines.newline();
        }
        lines.key = .{ .item = count, .part = 2 };
        if (lines.width > 4) try lines.put_spaces(2, .{});
        try lines.put(app.notice(), lines.s_dim(), false);
        try lines.newline();
    }
    return .{
        .stable_end = stable_end,
        .has_live_timer = has_live_timer,
        .reached_first = start == first,
        .covered_start = start,
    };
}
fn draw_row(
    lines: *Lines,
    app: *const App,
    source: *const timeline.Timeline,
    row: timeline.RowView,
    count: u32,
    now_s: i64,
    now_ms: i64,
    children: *const ChildIndex,
    scripts: *ScriptCache,
) !void {
    const body = markdown.clip_utf8(row.body, BODY_BYTES_MAX);
    switch (row.kind) {
        .user_message => {
            if (body.len > 0) try draw_user_card(lines, body);
            try graphics.draw_prompt_images(lines, app.gpa, row);
        },
        .agent_message => {
            if (body.len == 0 and row.extra.len == 0) return;
            try draw_agent_block(lines, body, row.extra, row.body_code);
        },
        .tool_call => {
            try draw_tool_card(lines, app, row, body, now_ms, children, scripts);
            try graphics.draw_read_image(lines, app.gpa, app.cwd, row);
            var child = children.first_child(row.index);
            for (0..NESTED_CHILDREN_MAX) |_| {
                if (child == ChildIndex.NONE) break;
                try graphics.draw_read_image(lines, app.gpa, app.cwd, source.row(child));
                child = children.next_child(child);
            }
        },
        .command => try draw_command_card(lines, app, row, body),
        .reasoning => try draw_reasoning(
            lines,
            source,
            row,
            body,
            count,
            now_s,
            app.thinking_shown,
        ),
        .notice, .compaction, .request => {
            if (row.kind == .request) {
                if (row.state != .running) return;
                // The card above the editor shows this request.
                const head = app.open_request();
                if (head != null and std.mem.eql(u8, head.?.id, row.id)) return;
            }
            // The failed answer below this notice says the same error.
            if (std.meta.stringToEnum(wire.NoticeCode, row.title) == .retry_exhausted) return;
            try draw_notice_card(lines, row, body);
        },
        else => return,
    }
}

/// How long the reasoning row at `index` took until the next non-user row, in seconds.
fn thought_seconds(source: *const timeline.Timeline, index: u32, count: u32) ?i64 {
    if (index + 1 >= count) return null;
    const row = source.row(index);
    const next = source.row(index + 1);
    if (next.kind == .user_message) return null;
    const start = row.at_s orelse return null;
    const end = next.at_s orelse return null;
    if (end <= start) return null;
    return end - start;
}

fn format_thought_duration(buf: *[24]u8, seconds: i64) []const u8 {
    if (seconds < 60) {
        return std.mem.print(buf, "{d}s", .{seconds}) catch "";
    }
    if (seconds < 3600) {
        return std.mem.print(buf, "{d}m {d}s", .{
            @divFloor(seconds, 60),
            @mod(seconds, 60),
        }) catch "";
    }
    return std.mem.print(buf, "{d}h {d}m", .{
        @divFloor(seconds, 3600),
        @mod(@divFloor(seconds, 60), 60),
    }) catch "";
}

/// First non-empty line of a thought as plain text up to the first sentence end (no heading,
/// quote, list, bold, or inline-code markers).
fn thinking_preview(buffer: *[512]u8, text: []const u8) []const u8 {
    var iter = std.mem.splitScalar(u8, text, '\n');
    var line: []const u8 = "";
    while (iter.next()) |each| {
        line = std.mem.trim(u8, each, " \t\r");
        if (line.len > 0) break;
    }
    line = std.mem.trimStart(u8, line, "#>-+ ");
    if (std.mem.startsWith(u8, line, "**")) {
        if (std.mem.find(u8, line[2..], "**")) |end| {
            const tail = line[2 + end + 2 ..];
            if (tail.len == 0 or std.mem.startsWith(u8, tail, "**")) line = line[2 .. 2 + end];
        }
    }
    line = markdown.clip_utf8(line, buffer.len);
    @memcpy(buffer[0..line.len], line);
    var plain = buffer[0..line.len];
    for ([_][]const u8{ "*", "__", "`" }) |mark| {
        var write: usize = 0;
        var read_pos: usize = 0;
        while (read_pos < plain.len) {
            if (std.mem.startsWith(u8, plain[read_pos..], mark)) {
                read_pos += mark.len;
            } else {
                plain[write] = plain[read_pos];
                write += 1;
                read_pos += 1;
            }
        }
        plain = plain[0..write];
    }
    const trimmed = std.mem.trim(u8, plain, "_ ");
    if (std.mem.find(u8, trimmed, ". ")) |end| return trimmed[0 .. end + 1];
    return trimmed;
}

/// A thinking row: muted and dim. Collapsed, it shows live progress or elapsed duration and the
/// first line of the text (or a redacted/empty fallback); Ctrl+T shows the whole text.
fn draw_reasoning(
    lines: *Lines,
    source: *const timeline.Timeline,
    row: timeline.RowView,
    body: []const u8,
    count: u32,
    now_s: i64,
    shown: bool,
) !void {
    const text = std.mem.trim(u8, body, " \t\r\n");
    const live = (row.state == .running or row.state == .pending) and row.index + 1 >= count;
    const dur_s: ?i64 = if (live)
        (if (row.at_s) |start_s| if (now_s > start_s) now_s - start_s else null else null)
    else
        thought_seconds(source, row.index, count);
    var dur_buf: [24]u8 = undefined;
    const dur: []const u8 = if (dur_s) |s| format_thought_duration(&dur_buf, s) else "";
    const style = lines.s_dim();
    const live_glyph_style: Style = .{ .fg = lines.palette.accent, .mods = .{ .bold = true } };
    if (!shown) {
        if (live) {
            try lines.put("… ", live_glyph_style, false);
            try lines.put("Thinking", style, false);
        } else {
            try lines.put("▸ Thinking", style, false);
        }
        if (dur.len > 0) {
            try lines.put(" (", style, false);
            try lines.put(dur, style, false);
            try lines.put(")", style, false);
        } else if (live and text.len == 0) {
            try lines.put("…", style, false);
        }
        if (text.len > 0) {
            var preview_buf: [512]u8 = undefined;
            const preview = thinking_preview(&preview_buf, text);
            if (preview.len > 0) {
                try lines.put(" · ", style, false);
                try lines.put(preview, style, false);
            }
        }
        try lines.newline();
        return;
    }
    if (live) {
        try lines.put("▾ ", live_glyph_style, false);
        try lines.put("Thinking", style, false);
    } else {
        try lines.put("▾ Thinking", style, false);
    }
    if (dur.len > 0) {
        try lines.put(" (", style, false);
        try lines.put(dur, style, false);
        try lines.put(")", style, false);
    } else if (live) {
        try lines.put("…", style, false);
    }
    try lines.newline();
    if (text.len == 0) return;
    const indent: u16 = if (lines.width > 4) 2 else 0;
    var iter = std.mem.splitScalar(u8, text, '\n');
    for (0..text.len + 1) |_| {
        const line = std.mem.trimEnd(u8, iter.next() orelse break, "\r");
        try lines.put_spaces(indent, .{});
        if (line.len > 0) try lines.put_words(.{ .bytes = line, .plain = style }, indent);
        try lines.newline();
    }
}

fn state_icon(state: timeline.State) []const u8 {
    return switch (state) {
        .completed => "✓",
        .failed => "✗",
        .pending, .running => "…",
    };
}

fn state_color(pal: theme.Palette, state: timeline.State) Color {
    return switch (state) {
        .completed => pal.success,
        .failed => pal.danger,
        .pending, .running => pal.warning,
    };
}

fn format_duration(
    buf: *[24]u8,
    duration_ms: ?i64,
    started_ms: i64,
    state: timeline.State,
    now_ms: i64,
) []const u8 {
    const ms: i64 = duration_ms orelse if ((state == .running or state == .pending) and
        started_ms > 0 and now_ms > started_ms)
        now_ms - started_ms
    else
        return "";
    if (ms < 0) return "";
    if (ms < 1000) return std.mem.print(buf, "{d}ms", .{ms}) catch "";
    if (ms < 60_000) {
        const secs: f64 = @as(f64, @floatFromInt(ms)) / 1000.0;
        return std.mem.print(buf, "{d:.1}s", .{secs}) catch "";
    }
    const total_s = @divTrunc(ms, 1000);
    return std.mem.print(buf, "{d}m{d}s", .{ @divTrunc(total_s, 60), @rem(total_s, 60) }) catch "";
}

fn trim_trailing_newline(text: []const u8) []const u8 {
    var out = text;
    if (out.len > 0 and out[out.len - 1] == '\n') out = out[0 .. out.len - 1];
    if (out.len > 0 and out[out.len - 1] == '\r') out = out[0 .. out.len - 1];
    return out;
}

fn count_text_lines(text: []const u8) usize {
    const trimmed = trim_trailing_newline(text);
    if (trimmed.len == 0) return 0;
    return std.mem.count(u8, trimmed, "\n") + 1;
}

fn draw_collapse_note(
    lines: *Lines,
    hidden: usize,
    earlier: bool,
    indent: u16,
    bg: Color,
) !void {
    if (hidden == 0) return;
    if (indent > 0) try lines.put_spaces(indent, .{ .bg = bg });
    var buf: [64]u8 = undefined;
    const noun: []const u8 = if (hidden == 1) "line" else "lines";
    const msg = if (earlier)
        std.mem.print(&buf, "… (+{d} earlier {s}, Ctrl+O to expand)", .{ hidden, noun }) catch ""
    else
        std.mem.print(&buf, "… (+{d} {s}, Ctrl+O to expand)", .{ hidden, noun }) catch "";
    try lines.put(msg, .{ .fg = lines.palette.muted, .bg = bg, .mods = .{ .dim = true } }, false);
    try lines.fill_row(bg);
}

fn draw_highlighted_lines(
    lines: *Lines,
    text: []const u8,
    spans: []const timeline.CodeSpan,
    max_lines: usize,
    expanded: bool,
    indent: u16,
    fallback_fg: Color,
) !void {
    const trimmed = trim_trailing_newline(text);
    if (trimmed.len == 0) return;
    const bg = lines.palette.surface;
    const limit = if (expanded) EXPANDED_LINES_MAX else max_lines;
    const total = count_text_lines(trimmed);
    var shown: usize = 0;
    var offset: usize = 0;
    var it = std.mem.splitScalar(u8, trimmed, '\n');
    for (0..@min(total, EXPANDED_LINES_MAX + 1)) |_| {
        const raw = it.next() orelse break;
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (shown < limit) {
            if (indent > 0) try lines.put_spaces(indent, .{ .bg = bg });
            try lines.put_highlighted_slice(line, @intCast(offset), spans, bg, fallback_fg);
            try lines.fill_row(bg);
            shown += 1;
        }
        offset += raw.len + 1;
    }
    if (total > shown) {
        try draw_collapse_note(lines, total - shown, false, indent, bg);
    }
}

fn draw_head_lines(
    lines: *Lines,
    text: []const u8,
    max_lines: usize,
    expanded: bool,
    indent: u16,
    fg: Color,
) !void {
    const trimmed = trim_trailing_newline(text);
    if (trimmed.len == 0) return;
    const bg = lines.palette.surface;
    const total = count_text_lines(trimmed);
    const limit = if (expanded) EXPANDED_LINES_MAX else max_lines;
    var shown: usize = 0;
    var it = std.mem.splitScalar(u8, trimmed, '\n');
    for (0..@min(total, EXPANDED_LINES_MAX + 1)) |_| {
        const raw = it.next() orelse break;
        if (shown >= limit) break;
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (indent > 0) try lines.put_spaces(indent, .{ .bg = bg });
        try lines.put(line, .{ .fg = fg, .bg = bg }, false);
        try lines.fill_row(bg);
        shown += 1;
    }
    if (total > shown) {
        try draw_collapse_note(lines, total - shown, false, indent, bg);
    }
}

fn draw_tail_lines(
    lines: *Lines,
    text: []const u8,
    max_lines: usize,
    expanded: bool,
    indent: u16,
    fg: Color,
) !void {
    const trimmed = trim_trailing_newline(text);
    if (trimmed.len == 0) return;
    const bg = lines.palette.surface;
    const total = count_text_lines(trimmed);
    const limit = if (expanded) EXPANDED_LINES_MAX else max_lines;
    const skip = if (total > limit) total - limit else 0;
    if (skip > 0) {
        try draw_collapse_note(lines, skip, true, indent, bg);
    }
    var it = std.mem.splitScalar(u8, trimmed, '\n');
    var idx: usize = 0;
    for (0..total) |_| {
        const raw = it.next() orelse break;
        defer idx += 1;
        if (idx < skip) continue;
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (indent > 0) try lines.put_spaces(indent, .{ .bg = bg });
        try lines.put(line, .{ .fg = fg, .bg = bg }, false);
        try lines.fill_row(bg);
    }
}

const HunkNumbers = struct { old: u32, new: u32 };

fn parse_hunk_header(line: []const u8) ?HunkNumbers {
    if (!std.mem.startsWith(u8, line, "@@ ")) return null;
    const minus = std.mem.findScalar(u8, line[3..], '-') orelse return null;
    const after_minus = line[3 + minus + 1 ..];
    const old_end = std.mem.findAny(u8, after_minus, ", ") orelse return null;
    const old_start = std.fmt.parseInt(u32, after_minus[0..old_end], 10) catch return null;
    const plus = std.mem.findScalar(u8, after_minus[old_end..], '+') orelse return null;
    const after_plus = after_minus[old_end + plus + 1 ..];
    const new_end = std.mem.findAny(u8, after_plus, ", ") orelse after_plus.len;
    const new_start = std.fmt.parseInt(u32, after_plus[0..new_end], 10) catch return null;
    return .{ .old = old_start, .new = new_start };
}

fn draw_unified_diff(
    lines: *Lines,
    patch: []const u8,
    spans: []const timeline.CodeSpan,
    expanded: bool,
    indent: u16,
) !void {
    const trimmed = trim_trailing_newline(patch);
    if (trimmed.len == 0) return;
    const bg_surface = lines.palette.surface;
    const limit = if (expanded) EXPANDED_LINES_MAX else COLLAPSE_DIFF_LINES;
    const total = count_text_lines(trimmed);
    var shown: usize = 0;
    var old_line: u32 = 0;
    var new_line: u32 = 0;
    var have_hunk = false;
    var offset: usize = 0;
    var it = std.mem.splitScalar(u8, trimmed, '\n');

    for (0..total) |_| {
        const raw = it.next() orelse break;
        const line_start = offset;
        offset += raw.len + 1;
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (shown >= limit) continue;

        const dim_muted: Style = .{
            .fg = lines.palette.muted,
            .bg = bg_surface,
            .mods = .{ .dim = true },
        };
        if (line.len > 0 and line[0] == timeline.PATCH_PATH_MARK) {
            have_hunk = false;
            if (indent > 0) try lines.put_spaces(indent, .{ .bg = bg_surface });
            try lines.put(line[1..], .{
                .fg = lines.palette.strong,
                .bg = bg_surface,
                .mods = .{ .bold = true },
            }, false);
            try lines.fill_row(bg_surface);
            shown += 1;
            continue;
        }
        if (parse_hunk_header(line)) |hunk| {
            old_line = hunk.old;
            new_line = hunk.new;
            have_hunk = true;
            if (indent > 0) try lines.put_spaces(indent, .{ .bg = bg_surface });
            try lines.put(line, .{
                .fg = lines.palette.accent,
                .bg = bg_surface,
                .mods = .{ .dim = true },
            }, false);
            try lines.fill_row(bg_surface);
            shown += 1;
            continue;
        }
        if (std.mem.startsWith(u8, line, "--- ") or
            std.mem.startsWith(u8, line, "+++ ") or
            std.mem.startsWith(u8, line, "diff --git "))
        {
            if (indent > 0) try lines.put_spaces(indent, .{ .bg = bg_surface });
            try lines.put(line, dim_muted, false);
            try lines.fill_row(bg_surface);
            shown += 1;
            continue;
        }
        if (line.len > 0 and line[0] == '\\') {
            if (indent > 0) try lines.put_spaces(indent, .{ .bg = bg_surface });
            try lines.put(line, dim_muted, false);
            try lines.fill_row(bg_surface);
            shown += 1;
            continue;
        }

        const kind: enum { add, remove, context } = if (line.len > 0 and line[0] == '+')
            .add
        else if (line.len > 0 and line[0] == '-')
            .remove
        else
            .context;

        const row_bg: Color = switch (kind) {
            .add => lines.palette.diff_add_bg,
            .remove => lines.palette.diff_remove_bg,
            .context => bg_surface,
        };
        if (indent > 0) try lines.put_spaces(indent, .{ .bg = row_bg });
        if (have_hunk) {
            var num_buf: [16]u8 = undefined;
            const num_text = switch (kind) {
                .add => std.mem.print(&num_buf, "     {d:>4} ", .{new_line}) catch "          ",
                .remove => std.mem.print(&num_buf, "{d:>4}      ", .{old_line}) catch "          ",
                .context => std.mem.print(
                    &num_buf,
                    "{d:>4} {d:>4} ",
                    .{ old_line, new_line },
                ) catch "          ",
            };
            try lines.put(num_text, .{ .fg = lines.palette.line_number, .bg = row_bg }, false);
        }
        switch (kind) {
            .add => {
                const add_g: Style = .{
                    .fg = lines.palette.diff_add_gutter,
                    .bg = row_bg,
                    .mods = .{ .bold = true },
                };
                try lines.put("+", add_g, false);
                try lines.put(" ", .{ .bg = row_bg }, false);
                try lines.put_highlighted_slice(
                    line[1..],
                    @intCast(line_start + 1),
                    spans,
                    row_bg,
                    lines.palette.text,
                );
                new_line += 1;
            },
            .remove => {
                const rem_g: Style = .{
                    .fg = lines.palette.diff_remove_gutter,
                    .bg = row_bg,
                    .mods = .{ .bold = true },
                };
                try lines.put("-", rem_g, false);
                try lines.put(" ", .{ .bg = row_bg }, false);
                try lines.put_highlighted_slice(
                    line[1..],
                    @intCast(line_start + 1),
                    spans,
                    row_bg,
                    lines.palette.text,
                );
                old_line += 1;
            },
            .context => {
                try lines.put("  ", .{ .bg = row_bg }, false);
                const skip_prefix: usize = @intFromBool(line.len > 0 and line[0] == ' ');
                try lines.put_highlighted_slice(
                    line[skip_prefix..],
                    @intCast(line_start + skip_prefix),
                    spans,
                    row_bg,
                    lines.palette.text,
                );
                if (have_hunk) {
                    old_line += 1;
                    new_line += 1;
                }
            },
        }
        try lines.fill_row(row_bg);
        shown += 1;
    }
    if (total > shown) {
        try draw_collapse_note(lines, total - shown, false, indent, bg_surface);
    }
}

const GUIDE_MARK = "[ymir guide] ";

/// Parses `"Command exited with code N"` at the end of bash tool output.
fn parse_bash_exit_code(output: []const u8) ?u32 {
    const clean = blk: {
        if (std.mem.startsWith(u8, output, GUIDE_MARK)) break :blk "";
        const at_guide = std.mem.find(u8, output, "\n" ++ GUIDE_MARK) orelse break :blk output;
        break :blk output[0..at_guide];
    };
    const mark = "Command exited with code ";
    const text = std.mem.trimEnd(u8, clean, "\r\n ");
    const k = std.mem.findLast(u8, text, mark) orelse return null;
    if (k > 0 and text[k - 1] != '\n') return null;
    const digits = text[k + mark.len ..];
    if (digits.len == 0 or digits.len > 4) return null;
    var code: u32 = 0;
    for (digits) |c| {
        if (c < '0' or c > '9') return null;
        code = code * 10 + (c - '0');
    }
    return code;
}

/// Clips `text` in the middle with `…` so its display width fits within `max_cols`.
fn clip_middle(lines: *const Lines, text: []const u8, max_cols: u16, buf: *[512]u8) []const u8 {
    if (max_cols == 0) return "";
    const full_width = cells.display_width_capped(text, lines.method, @as(u32, max_cols) + 1);
    if (full_width <= max_cols) return text;
    if (max_cols <= 2) return "…";
    const keep_cols = max_cols - 1;
    const head_cols = keep_cols / 2;
    const tail_cols = keep_cols - head_cols;
    const ellipsis_len = "…".len;
    const head_byte_cap = (buf.len - ellipsis_len) / 2;

    var head_end: usize = 0;
    var used_head: u16 = 0;
    var seg: cells.Segmenter = .{ .text = text, .method = lines.method };
    for (0..text.len) |_| {
        const g = seg.next() orelse break;
        if (used_head + g.width > head_cols) break;
        if (seg.position > head_byte_cap) break;
        used_head += g.width;
        head_end = seg.position;
    }

    const ring_cap = 512;
    var starts: [ring_cap]usize = undefined;
    var widths: [ring_cap]u8 = undefined;
    var ring_write: usize = 0;
    var ring_len: usize = 0;
    var seg2: cells.Segmenter = .{ .text = text[head_end..], .method = lines.method };
    for (0..text.len - head_end) |_| {
        const start_pos = head_end + seg2.position;
        const g = seg2.next() orelse break;
        starts[ring_write] = start_pos;
        widths[ring_write] = g.width;
        ring_write = (ring_write + 1) % ring_cap;
        if (ring_len < ring_cap) ring_len += 1;
    }
    var tail_start: usize = text.len;
    var used_tail: u16 = 0;
    for (0..ring_len) |step| {
        const idx = (ring_write + ring_cap - 1 - step) % ring_cap;
        if (used_tail + widths[idx] > tail_cols) break;
        if (head_end + ellipsis_len + (text.len - starts[idx]) > buf.len) break;
        used_tail += widths[idx];
        tail_start = starts[idx];
    }

    var w: Writer = .fixed(buf);
    buf_write(&w, text[0..head_end]);
    buf_write(&w, "…");
    if (tail_start < text.len) buf_write(&w, text[tail_start..]);
    return w.buffered();
}

/// The subject of a call while its approval card is open: that card names the real one.
const ASKED_SUBJECT = "waits for your answer";

fn is_asked(app: *const App, row_id: []const u8) bool {
    const head = app.open_request() orelse return false;
    return std.mem.eql(u8, head.call, row_id);
}

fn draw_tool_card(
    lines: *Lines,
    app: *const App,
    row: timeline.RowView,
    body: []const u8,
    now_ms: i64,
    children_index: *const ChildIndex,
    scripts: *ScriptCache,
) !void {
    const tool = if (row.detail == .tool) row.detail.tool else timeline.Tool{};
    if (tool.verb == .codemode) {
        return draw_codemode_card(lines, app, row, now_ms, children_index, scripts);
    }
    const bg = lines.palette.surface;
    const icon_style: Style = .{
        .fg = state_color(lines.palette, row.state),
        .bg = bg,
        .mods = .{ .bold = true },
    };
    const verb_style: Style = .{
        .fg = lines.palette.tool,
        .bg = bg,
        .mods = .{ .bold = true },
    };
    const dur_style: Style = .{
        .fg = lines.palette.muted,
        .bg = bg,
        .mods = .{ .dim = true },
    };

    // Prepare right-side metadata FIRST so subject clipping never pushes badges off-screen.
    var exit_buf: [24]u8 = undefined;
    var exit_badge: []const u8 = "";
    var exit_fg: Color = lines.palette.success;
    if ((tool.verb == .bash or tool.verb == .shell_list) and
        (row.state == .completed or row.state == .failed) and
        (body.len > 0 or row.state == .failed))
    {
        const code: u32 = parse_bash_exit_code(body) orelse
            (if (row.state == .completed) @as(u32, 0) else @as(u32, 1));
        exit_badge = std.mem.print(&exit_buf, "[exit {d}]", .{code}) catch "";
        exit_fg = if (code == 0 and row.state == .completed)
            lines.palette.success
        else
            lines.palette.danger;
    }
    var dur_buf: [24]u8 = undefined;
    const dur = format_duration(&dur_buf, tool.duration_ms, tool.started_ms, row.state, now_ms);
    const exit_w: u16 = if (exit_badge.len > 0) lines.measure(exit_badge) else 0;
    const dur_w: u16 = if (dur.len > 0) lines.measure(dur) else 0;
    const right_pad: u16 = if (lines.width > 6) 1 else 0;
    const meta_w: u16 = (if (exit_w > 0) exit_w + 2 else 0) +
        (if (dur_w > 0) dur_w + 2 else 0) + right_pad;

    try lines.put(state_icon(row.state), icon_style, false);
    try lines.put(" ", .{ .bg = bg }, false);
    const verb_label = if (row.tool_verb.len > 0) row.tool_verb else row.title;
    try lines.put(verb_label, verb_style, false);

    const subj_end = std.mem.findAny(u8, row.subject, "\r\n") orelse row.subject.len;
    const subject = if (is_asked(app, row.id)) ASKED_SUBJECT else row.subject[0..subj_end];
    if (subject.len > 0 and lines.column + 1 < lines.width) {
        const budget = lines.width -| lines.column -| 1 -| meta_w;
        if (budget > 0) {
            var clip_buf: [512]u8 = undefined;
            const shown = clip_middle(lines, subject, budget, &clip_buf);
            if (shown.len > 0) {
                try lines.put(" ", .{ .bg = bg }, false);
                try lines.put(shown, .{ .fg = lines.palette.text, .bg = bg }, false);
            }
        }
    }

    const total_right = (if (exit_w > 0) exit_w else 0) +
        (if (exit_w > 0 and dur_w > 0) @as(u16, 2) else 0) +
        (if (dur_w > 0) dur_w else 0);
    if (total_right > 0 and lines.column + total_right + 2 + right_pad <= lines.width) {
        const target = lines.width - total_right - right_pad;
        if (lines.column < target) {
            try lines.put_spaces(target - lines.column, .{ .bg = bg });
        }
        if (exit_w > 0) {
            try lines.put(
                exit_badge,
                .{ .fg = exit_fg, .bg = bg, .mods = .{ .bold = true } },
                false,
            );
            if (dur_w > 0) try lines.put("  ", .{ .bg = bg }, false);
        }
        if (dur_w > 0) {
            try lines.put(dur, dur_style, false);
        }
    } else {
        if (exit_w > 0 and lines.column + exit_w + 2 <= lines.width) {
            try lines.put("  ", .{ .bg = bg }, false);
            try lines.put(
                exit_badge,
                .{ .fg = exit_fg, .bg = bg, .mods = .{ .bold = true } },
                false,
            );
        }
        if (dur_w > 0 and lines.column + dur_w + 2 <= lines.width) {
            try lines.put("  ", .{ .bg = bg }, false);
            try lines.put(dur, dur_style, false);
        }
    }
    try lines.fill_row(bg);

    const indent: u16 = if (lines.width > 6) 2 else 0;
    if (row.patch.len > 0) {
        try draw_unified_diff(lines, row.patch, row.patch_code, app.tools_expanded, indent);
    } else if (tool.block_kind == .diff and row.block.len > 0) {
        try draw_unified_diff(lines, row.block, &.{}, app.tools_expanded, indent);
    }

    if (row.state == .failed and body.len > 0) {
        try draw_tail_lines(
            lines,
            body,
            COLLAPSE_OUTPUT_LINES,
            app.tools_expanded,
            indent,
            lines.palette.danger_text,
        );
    } else if (tool.verb == .read and body.len > 0) {
        try draw_highlighted_lines(
            lines,
            body,
            row.body_code,
            COLLAPSE_OUTPUT_LINES,
            app.tools_expanded,
            indent,
            lines.palette.text,
        );
    } else if ((tool.verb == .bash or tool.verb == .shell_list) and body.len > 0) {
        try draw_tail_lines(
            lines,
            body,
            COLLAPSE_OUTPUT_LINES,
            app.tools_expanded,
            indent,
            lines.palette.text,
        );
    } else if (app.tools_expanded and body.len > 0 and row.patch.len == 0) {
        try draw_highlighted_lines(
            lines,
            body,
            row.body_code,
            COLLAPSE_OUTPUT_LINES,
            true,
            indent,
            lines.palette.text,
        );
    }
}

fn buf_write(w: *Writer, bytes: []const u8) void {
    w.writeAll(bytes) catch return;
}

fn buf_print(w: *Writer, comptime fmt: []const u8, args: anytype) void {
    w.print(fmt, args) catch return;
}
/// The columns that the text of a closed script card keeps: under the first number the count of
/// calls goes, under the second the time goes too.
const SCRIPT_TEXT_COLUMNS_COUNT: u16 = 8;
const SCRIPT_TEXT_COLUMNS_TIME: u16 = 3;
/// The rows of the reason of a failure at most.
const SCRIPT_REASON_ROWS_MAX: u32 = 2;

/// The card of a script. Closed it is one line, and a failure adds a preview: the reason and the
/// statement that failed. Open (Ctrl+O) it has the code, the calls and the output, in this order.
fn draw_codemode_card(
    lines: *Lines,
    app: *const App,
    row: timeline.RowView,
    now_ms: i64,
    children_index: *const ChildIndex,
    scripts: *ScriptCache,
) !void {
    const source = app.chat_timeline();
    const phase: script_card.Phase = .of(row);
    const open = app.tools_expanded;
    var calls: script_card.Calls = .{};
    var patched: u32 = 0;
    var cur = children_index.first_child(row.index);
    while (cur != ChildIndex.NONE) : (cur = children_index.next_child(cur)) {
        const child = source.row(cur);
        calls.add(child);
        if (child.patch.len > 0) patched += 1;
    }
    try draw_script_head(lines, row, source, &calls, open, now_ms);

    const indent: u16 = if (lines.width > 6) 2 else 0;
    var reason_buffer: [script_card.LINE_BYTES_MAX]u8 = undefined;
    const reason: script_card.Reason = if (phase.is_failure()) .of(row.body) else .{};
    const reason_text = reason.write(&reason_buffer);
    try draw_script_reason(lines, reason_text, indent);

    var code: ScriptCode = .{};
    const code_source = script_card.source_of(row);
    if (code_source.len > 0 and (open or phase.is_failure())) {
        const shown = try scripts.get(app.gpa, row);
        code.has_layout = shown.has_layout(phase == .running);
        const executed = !code.has_layout;
        const form: lua_format.Form = if (executed) .executed else .formatted;
        code.text = trim_trailing_newline(if (executed) code_source else shown.text);
        code.spans = if (executed) shown.source_spans else shown.text_spans;
        if (phase.is_failure()) {
            const line = script_card.error_line_of(row);
            code.failed = shown.statement_at(code_source, line, form);
        }
    }
    var is_cut = false;
    if (!open) {
        try draw_script_preview(lines, code, indent);
    } else if (code.text.len > 0) {
        is_cut = try draw_script_code(lines, app, code, script_card.is_repaired(row), indent);
    }

    const calls_limit = if (app.scripts_full) NESTED_CHILDREN_MAX else script_card.CALLS_SHOWN;
    const calls_shown = @min(calls.total, calls_limit);
    if (open and calls.total > 0) {
        is_cut = is_cut or calls.total > script_card.CALLS_SHOWN;
        var title_buffer: [script_card.LINE_BYTES_MAX]u8 = undefined;
        const title = script_card.calls_title(calls.total_of(row), calls.failed(), &title_buffer);
        var newest_buffer: [script_card.LINE_BYTES_MAX]u8 = undefined;
        const cut_title = std.mem.print(
            &newest_buffer,
            "{s} · newest {d}",
            .{ title, calls_shown },
        ) catch unreachable;
        try draw_script_title(lines, if (calls_shown < calls.total) cut_title else title, indent);
    }
    // A closed card has only the calls that changed a file, with their diffs.
    var skip = if (open) calls.total - calls_shown else 0;
    var left = if (open) calls_shown else patched;
    cur = children_index.first_child(row.index);
    while (cur != ChildIndex.NONE and left > 0) : (cur = children_index.next_child(cur)) {
        const child = source.row(cur);
        if (skip > 0) {
            skip -= 1;
            continue;
        }
        if (!open and child.patch.len == 0) continue;
        left -= 1;
        try draw_script_call(lines, app, child, left == 0, reason, now_ms, indent);
    }
    if (patched == 0 and row.patch.len > 0) {
        try draw_unified_diff(lines, row.patch, row.patch_code, open, indent);
    }
    if (!open) return;

    const output = trim_trailing_newline(script_card.output_of(row));
    if (output.len == 0) {
        if (phase == .passed or phase == .stopped) {
            try draw_script_title(lines, "Output (none)", indent);
        }
    } else if (!reason.alone) {
        const is_output_cut = try draw_script_output(lines, app, output, phase, indent);
        is_cut = is_cut or is_output_cut;
    }
    if (row.subject.len > 0 and row.index == children_index.newest_script) {
        try draw_script_hints(lines, app, is_cut);
    }
}

/// The closed line: the label, what the script did, and at the right the state with the count of
/// calls and the time. The text is cut first; the state, its sign and the chevron stay.
fn draw_script_head(
    lines: *Lines,
    row: timeline.RowView,
    source: *const timeline.Timeline,
    calls: *const script_card.Calls,
    open: bool,
    now_ms: i64,
) !void {
    const palette = lines.palette;
    const bg = palette.surface;
    const muted: Style = .{ .fg = palette.muted, .bg = bg };
    const phase: script_card.Phase = .of(row);
    const tool = row.detail.tool;
    const word: []const u8 = if (phase == .passed) "" else phase.word();
    const word_color = if (phase.is_failure()) palette.danger else palette.muted;
    const sign: []const u8 = if (phase == .stopped) "■" else state_icon(row.state);
    const sign_color = switch (phase) {
        .failed, .timed_out, .run_limit => palette.danger,
        .stopped => palette.muted,
        .running, .passed => state_color(palette, row.state),
    };
    var count_buffer: [32]u8 = undefined;
    const count: []const u8 = if (phase != .running or calls.total == 0)
        ""
    else
        std.mem.print(
            &count_buffer,
            "{d} {s}",
            .{ calls.total, if (calls.total == 1) "call" else "calls" },
        ) catch unreachable;
    const live_ms = if (tool.started_ms > 0) now_ms -| tool.started_ms else 0;
    const ms = if (phase == .running) live_ms else tool.duration_ms orelse 0;
    var time_buffer: [script_card.TIME_BYTES_MAX]u8 = undefined;
    const time = script_card.time_text(&time_buffer, ms, phase);

    const label = "Script";
    const label_width: u16 = label.len;
    const right_pad: u16 = if (lines.width > 6) 1 else 0;
    // The icon, the label and the gaps, then a space before the sign and one before the chevron.
    const fixed = 2 + label_width + 2 + 2 + 4 + right_pad;
    const room = lines.width -| fixed;
    const separator = " · ";
    var parts: [3][]const u8 = .{ word, count, time };
    var width: u16 = 0;
    for ([_]u16{ SCRIPT_TEXT_COLUMNS_COUNT, SCRIPT_TEXT_COLUMNS_TIME, 0 }, 0..) |least, step| {
        if (step > 0) parts[step] = "";
        width = 0;
        for (parts) |part| {
            if (part.len == 0) continue;
            width += lines.measure(part) + @as(u16, if (width > 0) separator.len - 1 else 0);
        }
        if (room >= width + least) break;
    }

    try lines.put("≡ ", muted, false);
    try lines.put(label, .{ .fg = palette.tool, .bg = bg, .mods = .{ .bold = true } }, false);
    var summary_buffer: [script_card.LINE_BYTES_MAX]u8 = undefined;
    const summary = script_card.summary(source, row, calls, &summary_buffer);
    const budget = room -| width;
    if (summary.len > 0 and budget > 0) {
        try lines.put_spaces(2, .{ .bg = bg });
        const whole = fit_columns(lines, summary, budget) == summary.len;
        const take = if (whole) summary.len else fit_columns(lines, summary, budget - 1);
        try lines.put(summary[0..take], muted, false);
        if (!whole) try lines.put("…", muted, false);
    }
    const right = width + 4 + right_pad;
    try lines.put_spaces(@max(lines.width -| right -| lines.column, 1), .{ .bg = bg });
    var is_first = true;
    for (parts, 0..) |part, index| {
        if (part.len == 0) continue;
        if (!is_first) try lines.put(separator, muted, false);
        is_first = false;
        const color = if (index == 0) word_color else palette.muted;
        try lines.put(part, .{ .fg = color, .bg = bg }, false);
    }
    try lines.put_spaces(1, .{ .bg = bg });
    try lines.put(sign, .{ .fg = sign_color, .bg = bg, .mods = .{ .bold = true } }, false);
    try lines.put(if (open) " ▾" else " ▸", muted, false);
    try lines.fill_row(bg);
}

/// Why the script failed, below its label.
fn draw_script_reason(lines: *Lines, reason: []const u8, indent: u16) !void {
    if (reason.len == 0) return;
    const bg = lines.palette.surface;
    const style: Style = .{ .fg = lines.palette.danger_text, .bg = bg };
    var rest = reason;
    for (0..SCRIPT_REASON_ROWS_MAX) |index| {
        try lines.put_spaces(indent * 2, .{ .bg = bg });
        const room = lines.width -| lines.column -| 1;
        const is_last = index + 1 == SCRIPT_REASON_ROWS_MAX;
        const cut = is_last and fit_columns(lines, rest, room) < rest.len;
        var take = fit_columns(lines, rest, if (cut) room -| 1 else room);
        if (!cut and take < rest.len) {
            if (std.mem.findScalarLast(u8, rest[0..take], ' ')) |space| {
                if (space > 0) take = space;
            }
        }
        try lines.put(rest[0..take], style, false);
        if (cut) try lines.put("…", style, false);
        try lines.fill_row(bg);
        rest = std.mem.trimStart(u8, rest[take..], " ");
        if (rest.len == 0 or take == 0) return;
    }
}

/// The code of a script in the form that the card shows.
const ScriptCode = struct {
    text: []const u8 = "",
    spans: []const timeline.CodeSpan = &.{},
    /// The statement that failed, as a range of `text`.
    failed: ?lua_format.Range = null,
    has_layout: bool = false,
};

/// The first lines of the statement that failed, in one color: the syntax colors are not
/// readable on the tint.
fn draw_script_preview(lines: *Lines, code: ScriptCode, indent: u16) !void {
    const range = code.failed orelse return;
    const end = @min(range.end, code.text.len);
    const before = code.text[0..@min(range.start, end)];
    const start = if (std.mem.findScalarLast(u8, before, '\n')) |newline| newline + 1 else 0;
    const text = trim_trailing_newline(code.text[start..end]);
    const total = count_text_lines(text);
    const box: ScriptBox = .{ .wrap = false, .indent = indent, .fg = lines.palette.text };
    var it = std.mem.splitScalar(u8, text, '\n');
    for (0..@min(total, script_card.PREVIEW_LINES_MAX)) |index| {
        const line = std.mem.trimEnd(u8, it.next() orelse break, "\r");
        const more = index + 1 == script_card.PREVIEW_LINES_MAX and
            total > script_card.PREVIEW_LINES_MAX;
        var buffer: [512]u8 = undefined;
        // A line that is too long for the buffer is cut at the width, with the same sign.
        const shown = if (more) std.mem.print(&buffer, "{s} …", .{line}) catch line else line;
        try draw_script_line(lines, shown, 0, true, box);
    }
}

fn draw_script_title(lines: *Lines, title: []const u8, indent: u16) !void {
    const bg = lines.palette.surface;
    try lines.put_spaces(indent, .{ .bg = bg });
    const room = lines.width -| lines.column;
    try lines.put(
        title[0..fit_columns(lines, title, room)],
        .{ .fg = lines.palette.muted, .bg = bg },
        false,
    );
    try lines.fill_row(bg);
}

/// Returns whether the section is longer than it shows at first.
fn draw_script_code(
    lines: *Lines,
    app: *const App,
    code: ScriptCode,
    repaired: bool,
    indent: u16,
) !bool {
    const total: u32 = @intCast(count_text_lines(code.text));
    const limit = if (app.scripts_full) SCRIPT_LINES_MAX else script_card.CODE_LINES_SHOWN;
    const shown = @min(total, limit);
    const failed_line: ?u32 = if (code.failed) |range|
        @intCast(std.mem.countScalar(u8, code.text[0..@min(range.start, code.text.len)], '\n'))
    else
        null;
    var buffer: [script_card.LINE_BYTES_MAX]u8 = undefined;
    try draw_script_title(lines, script_card.code_title(shown, total, repaired, &buffer), indent);
    try draw_script_lines(
        lines,
        code.text,
        script_card.first_code_line(total, shown, failed_line),
        shown,
        .{
            .spans = code.spans,
            .failed = code.failed,
            .wrap = app.script_wrap,
            .indent = indent,
            .fg = lines.palette.text,
        },
    );
    return total > script_card.CODE_LINES_SHOWN;
}

/// Returns whether the section is longer than it shows at first.
fn draw_script_output(
    lines: *Lines,
    app: *const App,
    output: []const u8,
    phase: script_card.Phase,
    indent: u16,
) !bool {
    const total: u32 = @intCast(count_text_lines(output));
    const limit = if (app.scripts_full) SCRIPT_LINES_MAX else script_card.OUTPUT_LINES_SHOWN;
    const shown = @min(total, limit);
    var buffer: [script_card.LINE_BYTES_MAX]u8 = undefined;
    try draw_script_title(lines, script_card.output_title(shown, total, &buffer), indent);
    const palette = lines.palette;
    try draw_script_lines(lines, output, total - shown, shown, .{
        .wrap = app.script_wrap,
        .indent = indent,
        .fg = if (phase.is_failure()) palette.danger_text else palette.text,
    });
    return total > script_card.OUTPUT_LINES_SHOWN;
}

/// The keys of the open script cards, under the newest one. The first hints stay when the row is
/// narrow.
fn draw_script_hints(lines: *Lines, app: *const App, is_cut: bool) !void {
    const separator = " · ";
    const all_hints = [_][]const u8{
        if (!is_cut) "" else if (app.scripts_full) "Alt+A show less" else "Alt+A show all",
        "Alt+C copy code",
        if (app.script_wrap) "Alt+W no wrap" else "Alt+W wrap",
    };
    const right_pad: u16 = if (lines.width > 6) 1 else 0;
    var shown: usize = 0;
    var width: u16 = 0;
    for (all_hints) |hint| {
        const more = if (hint.len == 0) 0 else lines.measure(hint) +
            @as(u16, if (width > 0) separator.len - 1 else 0);
        if (width + more + right_pad > lines.width) break;
        width += more;
        shown += 1;
    }
    if (width == 0) return;
    const bg = lines.palette.surface;
    const style: Style = .{ .fg = lines.palette.muted, .bg = bg };
    try lines.put_spaces(lines.width - width - right_pad, .{ .bg = bg });
    var is_first = true;
    while (shown > 0) {
        shown -= 1;
        if (all_hints[shown].len == 0) continue;
        if (!is_first) try lines.put(separator, style, false);
        is_first = false;
        try lines.put(all_hints[shown], style, false);
    }
    try lines.fill_row(bg);
}

/// One call of a script: its row, its diff, and in an open card its text.
fn draw_script_call(
    lines: *Lines,
    app: *const App,
    child: timeline.RowView,
    is_last: bool,
    reason: script_card.Reason,
    now_ms: i64,
    indent: u16,
) !void {
    const bg = lines.palette.surface;
    const muted: Style = .{ .fg = lines.palette.muted, .bg = bg };
    const right_pad: u16 = if (lines.width > 6) 1 else 0;
    const tool = child.detail.tool;
    const conn_style: Style = .{ .fg = lines.palette.border_focus, .bg = bg };
    const c_icon_style: Style = .{
        .fg = state_color(lines.palette, child.state),
        .bg = bg,
        .mods = .{ .bold = true },
    };
    var c_dur_buf: [24]u8 = undefined;
    const c_dur = format_duration(
        &c_dur_buf,
        tool.duration_ms,
        tool.started_ms,
        child.state,
        now_ms,
    );
    const c_dur_w: u16 = if (c_dur.len > 0) lines.measure(c_dur) else 0;
    const c_meta_w: u16 = if (c_dur_w > 0) c_dur_w + 2 + right_pad else right_pad;

    if (indent > 0) try lines.put_spaces(indent, .{ .bg = bg });
    try lines.put(if (is_last) "└─ " else "├─ ", conn_style, false);
    const c_icon = if (child.state == .completed) "•" else state_icon(child.state);
    try lines.put(c_icon, c_icon_style, false);
    try lines.put(" ", .{ .bg = bg }, false);
    const c_verb = if (child.tool_verb.len > 0) child.tool_verb else child.title;
    try lines.put(c_verb, .{ .fg = lines.palette.tool, .bg = bg }, false);
    const c_end = std.mem.findAny(u8, child.subject, "\r\n") orelse child.subject.len;
    const c_subj = if (is_asked(app, child.id)) ASKED_SUBJECT else child.subject[0..c_end];
    if (c_subj.len > 0 and lines.column + 1 < lines.width) {
        const c_budget = lines.width -| lines.column -| 1 -| c_meta_w;
        if (c_budget > 0) {
            var c_clip_buf: [512]u8 = undefined;
            const c_shown = clip_middle(lines, c_subj, c_budget, &c_clip_buf);
            if (c_shown.len > 0) {
                try lines.put(" ", .{ .bg = bg }, false);
                try lines.put(c_shown, .{ .fg = lines.palette.text, .bg = bg }, false);
            }
        }
    }
    if (c_dur_w > 0 and lines.column + c_dur_w + 2 + right_pad <= lines.width) {
        const target = lines.width - c_dur_w - right_pad;
        if (lines.column < target) try lines.put_spaces(target - lines.column, .{ .bg = bg });
        try lines.put(c_dur, muted, false);
    } else if (c_dur_w > 0 and lines.column + c_dur_w + 2 <= lines.width) {
        try lines.put("  ", .{ .bg = bg }, false);
        try lines.put(c_dur, muted, false);
    }
    try lines.fill_row(bg);

    const child_indent: u16 = @min(indent + 3, lines.width -| 4);
    if (child.patch.len > 0) {
        try draw_unified_diff(
            lines,
            child.patch,
            child.patch_code,
            app.tools_expanded,
            child_indent,
        );
    }
    const c_body = markdown.clip_utf8(child.body, BODY_BYTES_MAX);
    const is_reason = reason.line.len > 0 and
        std.mem.eql(u8, std.mem.trim(u8, c_body, " \t\r\n"), reason.line);
    if (child.state == .failed and c_body.len > 0) {
        // The reason of the card has this text already.
        if (is_reason) return;
        try draw_tail_lines(
            lines,
            c_body,
            COLLAPSE_OUTPUT_LINES,
            app.tools_expanded,
            child_indent,
            lines.palette.danger_text,
        );
    } else if (app.tools_expanded and c_body.len > 0 and child.patch.len == 0) {
        if (tool.verb == .read or child.body_code.len > 0) {
            try draw_highlighted_lines(
                lines,
                c_body,
                child.body_code,
                COLLAPSE_OUTPUT_LINES,
                true,
                child_indent,
                lines.palette.text,
            );
        } else {
            try draw_tail_lines(
                lines,
                c_body,
                COLLAPSE_OUTPUT_LINES,
                true,
                child_indent,
                lines.palette.text,
            );
        }
    }
}

/// How `draw_script_lines` draws the code or the output of a script card.
const ScriptBox = struct {
    spans: []const timeline.CodeSpan = &.{},
    /// The statement that failed, as a range of the text.
    failed: ?lua_format.Range = null,
    wrap: bool,
    indent: u16,
    fg: Color,
};

/// `shown` lines of `text` from line `first` on.
fn draw_script_lines(
    lines: *Lines,
    text: []const u8,
    first: u32,
    shown: u32,
    box: ScriptBox,
) !void {
    var start: u32 = 0;
    var it = std.mem.splitScalar(u8, text, '\n');
    for (0..first + shown) |index| {
        const raw = it.next() orelse return;
        const end = start + @as(u32, @intCast(raw.len));
        if (index >= first) {
            const marked = if (box.failed) |range| range.has_line(start, end) else false;
            try draw_script_line(lines, std.mem.trimEnd(u8, raw, "\r"), start, marked, box);
        }
        start = end + 1;
    }
}

/// One line of the text of `box`, on more rows when it wraps. A bar and a tint over the whole
/// row mark a line of the statement that failed.
fn draw_script_line(
    lines: *Lines,
    line: []const u8,
    start: u32,
    marked: bool,
    box: ScriptBox,
) !void {
    const palette = lines.palette;
    const bg = if (marked) palette.diff_remove_bg else palette.canvas;
    const bar: []const u8 = if (marked) "▌ " else "  ";
    var done: usize = 0;
    for (0..line.len + 1) |_| {
        if (box.indent > 0) try lines.put_spaces(box.indent, .{ .bg = palette.surface });
        try lines.put(bar, .{ .fg = palette.danger, .bg = bg }, false);
        const rest = line[done..];
        const room = lines.width -| lines.column;
        var take = fit_columns(lines, rest, room);
        const cut = take < rest.len and (!box.wrap or take == 0);
        if (cut) take = fit_columns(lines, rest, room -| 1);
        const offset = start + @as(u32, @intCast(done));
        try lines.put_highlighted_slice(rest[0..take], offset, box.spans, bg, box.fg);
        if (cut) try lines.put("…", .{ .fg = palette.muted, .bg = bg }, false);
        try lines.fill_row(bg);
        done += take;
        if (cut or done == line.len) return;
    }
}

/// The length of the longest start of `text` that `columns` can show.
fn fit_columns(lines: *const Lines, text: []const u8, columns: u16) usize {
    if (cells.is_printable_ascii(text)) return @min(text.len, columns);
    var used: u32 = 0;
    var segmenter: cells.Segmenter = .{ .text = text, .method = lines.method };
    for (0..text.len) |_| {
        const before = segmenter.position;
        const grapheme = segmenter.next() orelse break;
        used += if (text[before] == '\t') TAB_COLUMNS else grapheme.width;
        if (used > columns) return before;
    }
    return text.len;
}

fn draw_command_card(
    lines: *Lines,
    app: *const App,
    row: timeline.RowView,
    body: []const u8,
) !void {
    const bg = lines.palette.surface;
    const cmd = if (row.detail == .command) row.detail.command else timeline.Command{};
    const failed = row.state == .failed or (cmd.exit != null and cmd.exit.? != 0);
    const icon_color = if (failed) lines.palette.danger else state_color(lines.palette, row.state);
    const icon_style: Style = .{ .fg = icon_color, .bg = bg, .mods = .{ .bold = true } };
    const cmd_style: Style = .{ .fg = lines.palette.tool, .bg = bg, .mods = .{ .bold = true } };

    var badge_buf: [24]u8 = undefined;
    var badge: []const u8 = "";
    var badge_fg: Color = lines.palette.success;
    if (cmd.exit) |code| {
        badge = std.mem.print(&badge_buf, "[exit {d}]", .{code}) catch "";
        badge_fg = if (code == 0) lines.palette.success else lines.palette.danger;
    }
    const badge_w: u16 = if (badge.len > 0) lines.measure(badge) else 0;
    const right_pad: u16 = if (lines.width > 6) 1 else 0;
    const meta_w: u16 = if (badge_w > 0) badge_w + 2 + right_pad else right_pad;

    try lines.put(state_icon(if (failed) .failed else row.state), icon_style, false);
    try lines.put(" ", .{ .bg = bg }, false);
    const cmd_end = std.mem.findAny(u8, row.title, "\r\n") orelse row.title.len;
    const cmd_budget = lines.width -| lines.column -| meta_w;
    var clip_buf: [512]u8 = undefined;
    const shown_cmd = clip_middle(lines, row.title[0..cmd_end], cmd_budget, &clip_buf);
    try lines.put(shown_cmd, cmd_style, false);

    if (badge_w > 0 and lines.column + badge_w + 2 + right_pad <= lines.width) {
        const target = lines.width - badge_w - right_pad;
        if (lines.column < target) try lines.put_spaces(target - lines.column, .{ .bg = bg });
        try lines.put(badge, .{ .fg = badge_fg, .bg = bg, .mods = .{ .bold = true } }, false);
    } else if (badge_w > 0 and lines.column + badge_w + 2 <= lines.width) {
        try lines.put("  ", .{ .bg = bg }, false);
        try lines.put(badge, .{ .fg = badge_fg, .bg = bg, .mods = .{ .bold = true } }, false);
    }
    try lines.fill_row(bg);

    if (body.len > 0) {
        const indent: u16 = if (lines.width > 6) 2 else 0;
        const body_fg = if (failed) lines.palette.danger_text else lines.palette.text;
        try draw_tail_lines(
            lines,
            body,
            COLLAPSE_OUTPUT_LINES,
            app.tools_expanded,
            indent,
            body_fg,
        );
    }
}

fn draw_user_card(lines: *Lines, body: []const u8) !void {
    const bg = lines.palette.surface;
    const bar_style: Style = .{ .fg = lines.palette.accent, .bg = bg };
    const text_style: Style = .{ .fg = lines.palette.strong, .bg = bg };
    const indent: u16 = if (lines.width > 4) 2 else 0;
    lines.right_pad = if (lines.width > 6) 1 else 0;
    defer lines.right_pad = 0;
    var src_lines = std.mem.splitScalar(u8, body, '\n');
    for (0..body.len + 1) |_| {
        const raw_line = src_lines.next() orelse break;
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (indent >= 2) {
            try lines.put("▎", bar_style, false);
            try lines.put(" ", .{ .bg = bg }, false);
        }
        if (line.len > 0) {
            try lines.put_words_styled(
                .{ .bytes = line, .plain = text_style },
                indent,
                if (indent >= 2) "▎" else "",
                bar_style,
                bg,
            );
        }
        try lines.fill_row(bg);
    }
}
fn draw_agent_block(
    lines: *Lines,
    body: []const u8,
    extra: []const u8,
    body_code: []const timeline.CodeSpan,
) !void {
    const prose_style: Style = .{ .fg = lines.palette.text };
    const rail: u16 = if (lines.width > 4) 2 else 0;
    var prev_blank = true;
    var pending_fence_gap = false;
    var content = markdown.Lines.init(body, true);
    for (0..body.len + 1) |_| {
        const line = content.next() orelse break;
        const bytes = content.bytes(line);
        if (pending_fence_gap) {
            pending_fence_gap = false;
            if (!(line.kind == .text and bytes.len == 0)) {
                try lines.newline();
                prev_blank = true;
            }
        }
        switch (line.kind) {
            .fence => {
                const bg = lines.palette.surface;
                const border_s: Style = .{ .fg = lines.palette.border, .bg = bg };
                if (content.in_code) {
                    if (!prev_blank and lines.lines.items.len > 0) try lines.newline();
                    const lang = std.mem.trim(u8, std.mem.trimStart(u8, bytes, " `"), " \t");
                    if (lines.width >= 6) {
                        if (lang.len > 0) {
                            const lang_style: Style = .{
                                .fg = lines.palette.faint,
                                .bg = bg,
                                .mods = .{ .dim = true },
                            };
                            try lines.put("╭─ ", border_s, false);
                            try lines.put(lang, lang_style, false);
                            if (lines.column + 1 < lines.width) {
                                try lines.put(" ", .{ .bg = bg }, false);
                                try lines.put_repeat("─", lines.width -| lines.column, border_s);
                            }
                        } else {
                            try lines.put("╭", border_s, false);
                            try lines.put_repeat("─", lines.width -| lines.column, border_s);
                        }
                    } else {
                        try lines.put_repeat("─", lines.width, border_s);
                    }
                    try lines.fill_row(bg);
                    prev_blank = false;
                } else {
                    if (lines.width >= 4) {
                        try lines.put("╰", border_s, false);
                        try lines.put_repeat("─", lines.width -| lines.column, border_s);
                    } else {
                        try lines.put_repeat("─", lines.width, border_s);
                    }
                    try lines.fill_row(bg);
                    prev_blank = false;
                    pending_fence_gap = true;
                }
            },
            .code => {
                const bg = lines.palette.surface;
                if (rail >= 2) {
                    try lines.put("│ ", .{ .fg = lines.palette.border, .bg = bg }, false);
                }
                try lines.put_highlighted_slice(
                    bytes,
                    line.start,
                    body_code,
                    bg,
                    lines.palette.text,
                );
                try lines.fill_row(bg);
                prev_blank = false;
            },
            .heading => {
                if (!prev_blank and lines.lines.items.len > 0) try lines.newline();
                if (rail > 0) try lines.put_spaces(rail, .{});
                const head = markdown.heading_of(bytes) orelse {
                    const display = try lines.style_text(bytes, prose_style);
                    try lines.put_words(display, rail);
                    try lines.newline();
                    prev_blank = false;
                    continue;
                };
                const h_style: Style = switch (head.level) {
                    1 => .{ .fg = lines.palette.accent, .mods = .{ .bold = true } },
                    2 => .{ .fg = lines.palette.strong, .mods = .{ .bold = true } },
                    else => .{ .fg = lines.palette.text, .mods = .{ .bold = true } },
                };
                const display = try lines.style_text(head.content, h_style);
                try lines.put_words(display, rail);
                try lines.newline();
                prev_blank = false;
            },
            .rule => {
                if (rail > 0) try lines.put_spaces(rail, .{});
                try lines.put_repeat("─", lines.width -| rail, .{ .fg = lines.palette.border });
                try lines.newline();
                prev_blank = false;
            },
            .list => {
                if (rail > 0) try lines.put_spaces(rail, .{});
                const item = markdown.list_item_of(bytes) orelse {
                    const display = try lines.style_text(bytes, prose_style);
                    try lines.put_words(display, rail);
                    try lines.newline();
                    prev_blank = false;
                    continue;
                };
                const lead: u16 = @intCast(@min(item.indent.len, lines.width / 3));
                if (lead > 0) try lines.put_spaces(lead, .{});
                switch (item.task) {
                    .done => try lines.put("☑ ", .{ .fg = lines.palette.success }, false),
                    .open => try lines.put("☐ ", .{ .fg = lines.palette.muted }, false),
                    .none => if (item.ordered()) {
                        try lines.put(item.marker, .{ .fg = lines.palette.accent }, false);
                        try lines.put(" ", .{}, false);
                    } else {
                        try lines.put("• ", .{ .fg = lines.palette.accent }, false);
                    },
                }
                const hang = @min(lines.column, lines.width -| 1);
                const display = try lines.style_text(item.content, prose_style);
                try lines.put_words(display, hang);
                try lines.newline();
                prev_blank = false;
            },
            .quote => {
                const q_style: Style = .{ .fg = lines.palette.muted, .mods = .{ .italic = true } };
                const bar_s: Style = .{ .fg = lines.palette.muted };
                if (rail >= 2) {
                    try lines.put("│ ", bar_s, false);
                }
                const hang = @min(lines.column, lines.width -| 1);
                const trimmed = std.mem.trimStart(u8, bytes, " \t");
                const after_gt = if (trimmed.len > 0 and trimmed[0] == '>')
                    trimmed[1..]
                else
                    trimmed;
                const content_bytes = if (after_gt.len > 0 and after_gt[0] == ' ')
                    after_gt[1..]
                else
                    after_gt;
                const display = try lines.style_text(content_bytes, q_style);
                try lines.put_words_styled(
                    display,
                    hang,
                    if (rail >= 2) "│" else "",
                    bar_s,
                    .default,
                );
                try lines.newline();
                prev_blank = false;
            },
            .table_head => try table_render.draw(lines, &content, line, prose_style),
            .table_body => {},
            .text => {
                if (bytes.len > 0) {
                    if (rail > 0) try lines.put_spaces(rail, .{});
                    const display = try lines.style_text(bytes, prose_style);
                    try lines.put_words(display, rail);
                    prev_blank = false;
                } else {
                    prev_blank = true;
                }
                try lines.newline();
            },
        }
    }
    if (extra.len > 0) {
        if (pending_fence_gap) try lines.newline();
        const details = markdown.clip_utf8(extra, BODY_BYTES_MAX);
        try lines.put_text(details, false, .{ .fg = lines.palette.danger_text }, rail);
        try lines.newline();
    }
}

const ACCESS_TAG = "[ymir access]";
const ACCESS_OPEN = "\n<access_control>";

/// The host puts its access rules in a block for the model. The user gets the words before the
/// block and the command that shows the rules. Null when `body` has no such block.
fn hide_access_block(body: []const u8, buffer: *[256]u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, body, ACCESS_TAG)) return null;
    const open = std.mem.find(u8, body, ACCESS_OPEN) orelse return null;
    const words = std.mem.trim(u8, body[ACCESS_TAG.len..open], " \r\n");
    const text = if (words.len > 0) words else "Access controls are on.";
    return std.mem.print(buffer, "{s} {s} /access shows them.", .{ ACCESS_TAG, text }) catch
        ACCESS_TAG;
}

fn draw_notice_card(lines: *Lines, row: timeline.RowView, body: []const u8) !void {
    const bg = lines.palette.surface;
    const level: wire.NoticeLevel = switch (row.detail) {
        .notice => |n| n.level,
        .request => .warning,
        else => .info,
    };
    const accent_color: Color = switch (level) {
        .warning => lines.palette.warning,
        .@"error" => lines.palette.danger,
        .info => lines.palette.accent,
    };
    const body_color: Color = switch (level) {
        .@"error" => lines.palette.danger_text,
        .warning => lines.palette.text,
        .info => lines.palette.muted,
    };
    const rule_style: Style = .{ .fg = accent_color, .bg = bg };
    const title_style: Style = .{ .fg = accent_color, .bg = bg, .mods = .{ .bold = true } };
    const body_style: Style = .{ .fg = body_color, .bg = bg };

    var title_buf: [96]u8 = undefined;
    var access_buf: [256]u8 = undefined;
    var display_body = body;
    const heading: []const u8 = blk: {
        if (row.kind == .request) break :blk "Waiting for input";
        if (row.kind == .compaction) {
            if (row.detail == .compaction and
                row.detail.compaction.tokens_before >= 0 and
                row.detail.compaction.tokens_after >= 0)
            {
                const comp = row.detail.compaction;
                var before_buf: [usage_format.TEXT_MAX]u8 = undefined;
                var after_buf: [usage_format.TEXT_MAX]u8 = undefined;
                const before_s = usage_format.tokens(&before_buf, @intCast(comp.tokens_before));
                const after_s = usage_format.tokens(&after_buf, @intCast(comp.tokens_after));
                break :blk std.mem.print(
                    &title_buf,
                    "Compacted {s} → {s}",
                    .{ before_s, after_s },
                ) catch "Compacted";
            }
            break :blk "Compacted";
        }
        const NoticeTag = enum { interrupted };
        const NoticeBody = enum { Interrupted };
        const body_interrupted = std.meta.stringToEnum(NoticeBody, body) == .Interrupted;
        if (std.meta.stringToEnum(NoticeTag, row.title) == .interrupted or body_interrupted) {
            if (body.len == 0 or body_interrupted) {
                display_body = "Send a message or /resume";
            }
            break :blk "Interrupted";
        }
        if (hide_access_block(body, &access_buf)) |shown| display_body = shown;
        if (row.title.len > 0) break :blk row.title;
        break :blk switch (level) {
            .warning => "Warning",
            .@"error" => "Error",
            .info => "Notice",
        };
    };

    try lines.put_rule(heading, title_style, rule_style, bg);
    if (display_body.len > 0) {
        const indent: u16 = if (lines.width > 4) 2 else 0;
        var src_lines = std.mem.splitScalar(u8, display_body, '\n');
        for (0..display_body.len + 1) |_| {
            const raw_line = src_lines.next() orelse break;
            const line = std.mem.trimEnd(u8, raw_line, "\r");
            if (indent > 0) try lines.put_spaces(indent, .{ .bg = bg });
            if (line.len > 0) {
                const st: StyledText = .{ .bytes = line, .plain = body_style };
                try lines.put_words_styled(st, indent, "", .{}, bg);
            }
            try lines.fill_row(bg);
        }
    }
}

fn layout_prompt(
    lines: *Lines,
    editor: *const App.Editor,
    spans_out: ?*std.ArrayList(hit.PromptRowSpan),
) !Position {
    const pad: u16 = if (lines.width > 4) 1 else 0;
    const full_width = lines.width;
    const content_width: u16 = if (full_width > 4) full_width - pad else full_width;
    const hang: u16 = if (content_width > pad + 3) pad + 2 else pad;
    lines.width = content_width;
    defer lines.width = full_width;
    const arena = lines.output.allocator;

    if (pad > 0) try lines.put_spaces(pad, .{});
    try lines.put("> ", .{ .fg = lines.palette.accent, .mods = .{ .bold = true } }, false);
    if (editor.len == 0) {
        const cursor = lines.position();
        if (spans_out) |spans| {
            try spans.append(arena, .{
                .start_col = lines.column,
                .byte_start = 0,
                .byte_end = 0,
            });
        }
        if (lines.column < content_width) {
            try lines.put(PROMPT_PLACEHOLDER, lines.s_dim(), false);
        }
        try lines.newline();
        return cursor;
    }
    var cursor: Position = .{ .x = lines.column, .y = 0 };
    var offset: usize = 0;
    var parts = std.mem.splitScalar(u8, editor.text(), '\n');
    for (0..editor.len + 1) |index| {
        const part = parts.next() orelse break;
        if (index > 0) {
            try lines.newline();
            if (hang > 0) try lines.put_spaces(hang, .{});
        }
        const wrap_width = lines.width -| lines.right_pad;
        var row_start_col = lines.column;
        var row_byte_start: usize = offset;
        var cursor_recorded = false;
        const part_has_cursor = offset <= editor.cursor and editor.cursor <= offset + part.len;
        const cut = if (part_has_cursor) editor.cursor - offset else 0;

        var segmenter: cells.Segmenter = .{ .text = part, .method = lines.method };
        for (0..part.len) |_| {
            const local_off = segmenter.position;
            if (part_has_cursor and !cursor_recorded and local_off == cut) {
                cursor = lines.position();
                if (cursor.x >= content_width) {
                    cursor.x = hang;
                    cursor.y += 1;
                }
                cursor_recorded = true;
            }
            const grapheme = segmenter.next() orelse break;
            if (grapheme.width > wrap_width -| hang) continue;
            if (lines.column + grapheme.width > wrap_width) {
                if (spans_out) |spans| {
                    try spans.append(arena, .{
                        .start_col = row_start_col,
                        .byte_start = @intCast(row_byte_start),
                        .byte_end = @intCast(offset + local_off),
                    });
                }
                try lines.wrap_newline(hang, "", .{}, .default);
                row_start_col = lines.column;
                row_byte_start = offset + local_off;
            }
            try lines.put_grapheme(&grapheme, lines.s_normal());
        }
        if (part_has_cursor and !cursor_recorded) {
            cursor = lines.position();
            if (cursor.x >= content_width) {
                cursor.x = hang;
                cursor.y += 1;
            }
        }
        if (spans_out) |spans| {
            try spans.append(arena, .{
                .start_col = row_start_col,
                .byte_start = @intCast(row_byte_start),
                .byte_end = @intCast(offset + part.len),
            });
        }
        offset += part.len + 1;
    }
    try lines.newline();
    if (cursor.y == lines.lines.items.len) {
        if (spans_out) |spans| {
            try spans.append(arena, .{
                .start_col = hang,
                .byte_start = editor.len,
                .byte_end = editor.len,
            });
        }
        try lines.newline();
    }
    return cursor;
}

/// The options of a select card shown at one time.
const REQUEST_OPTION_ROWS_MAX = 8;

/// The rows that the text of a card keeps in a small window: one of the text, and its mark.
const REQUEST_TEXT_ROWS_MIN = 2;

/// The rows of the reason of a question.
const REQUEST_WHY_ROWS_MAX = 3;

fn approval_label(decision: wire.ApprovalDecision) []const u8 {
    return switch (decision) {
        .once => "[y] Allow once",
        .session => "[s] Allow session",
        .project => "[p] Allow project",
        .deny => "[n] Deny",
        .cancel => "[Esc] Cancel",
    };
}

fn put_request_text(lines: *Lines, text: []const u8, style: Style) !void {
    const bg = lines.palette.surface;
    var parts = std.mem.splitScalar(u8, text, '\n');
    while (parts.next()) |part| {
        try lines.put_spaces(2, .{ .bg = bg });
        try put_card_run(lines, part, style);
        try lines.fill_row(bg);
    }
}

/// The rows that the buttons of an approval fill: `layout_request` wraps them the same way.
fn approval_rows(lines: *const Lines, head: *const App.OpenRequest) u32 {
    const lead: u32 = if (lines.width > 4) 2 else 0;
    var rows: u32 = 1;
    var column: u32 = 0;
    var decisions = head.decisions.iterator();
    while (decisions.next()) |decision| {
        const chip = lead + lines.measure(approval_label(decision));
        const gap: u32 = if (column > 0) 2 else 0;
        if (column > 0 and column + gap + chip > lines.width) {
            rows += 1;
            column = chip;
        } else column += gap + chip;
    }
    return rows;
}

/// The options of a select card that show in a card of `rows_max` rows: its rule, the least
/// part of its `text_rows`, the count of hidden lines and the hint stay beside them.
fn select_rows(head: *const App.OpenRequest, text_rows: u32, rows_max: u32) u32 {
    const count_rows: u32 = @intFromBool(head.content.len > 0);
    const fixed_rows = 1 + @min(text_rows, REQUEST_TEXT_ROWS_MIN) + count_rows + 1;
    return @min(head.choice_count(), REQUEST_OPTION_ROWS_MAX, @max(1, rows_max -| fixed_rows));
}

/// The rows that an open card needs to show a part of its text, all its choices and its hint.
fn request_rows_min(lines: *const Lines, app: *const App, head: *const App.OpenRequest) u32 {
    if (head.form() == .questions) {
        const answers = App.ask_row_count(head.questions[app.request_question]);
        // The rule, one row of text and the hint.
        return 3 + @min(answers, REQUEST_OPTION_ROWS_MAX);
    }
    const rows_max = std.math.maxInt(u32);
    const below = request_rows_below(lines, app, head, REQUEST_TEXT_ROWS_MIN, rows_max);
    return 1 + REQUEST_TEXT_ROWS_MIN + below;
}

/// The rows of a card under its text: the choices, and the hint. A call that writes a file also
/// has the row that counts its hidden lines.
fn request_rows_below(
    lines: *const Lines,
    app: *const App,
    head: *const App.OpenRequest,
    text_rows: u32,
    rows_max: u32,
) u32 {
    const hint_rows = 1;
    const count_rows: u32 = @intFromBool(head.content.len > 0);
    return hint_rows + switch (head.form()) {
        .approval => approval_rows(lines, head) + count_rows,
        .select => select_rows(head, text_rows, rows_max) + count_rows,
        .confirm => 1,
        .input, .editor => @as(u32, @intCast(
            std.mem.countScalar(u8, app.request_editor.text(), '\n'),
        )) + 1,
        .questions => unreachable,
    };
}

/// The text of a card in at most `rows_max` rows. A longer text shows a part, and its last row
/// says which part and the keys that move it, so that the user can read all of it.
fn put_request_window(
    lines: *Lines,
    text: *const Lines,
    app: *App,
    form: App.RequestForm,
    rows_max: u32,
) !void {
    assert(rows_max > 0);
    const count: u32 = @intCast(text.lines.items.len);
    app.request_text_rows = 0;
    if (count <= rows_max) return lines.put_rows(text, 0, count);
    const shown = rows_max - 1;
    var buffer: [96]u8 = undefined;
    const mark = if (shown == 0)
        std.mem.print(&buffer, "… {d} rows do not fit: use a taller window", .{count}) catch
            unreachable
    else mark: {
        app.request_scroll = @min(app.request_scroll, count - shown);
        app.request_text_rows = shown;
        const first = app.request_scroll;
        try lines.put_rows(text, first, first + shown);
        const keys: []const u8 = switch (form) {
            .approval, .confirm => "Up/Down, PgUp/PgDn",
            .select, .input, .editor, .questions => "PgUp/PgDn",
        };
        break :mark std.mem.print(&buffer, "… rows {d}-{d} of {d} · {s}: read the rest", .{
            first + 1, first + shown, count, keys,
        }) catch unreachable;
    };
    const bg = lines.palette.surface;
    const bold: cells.Mods = .{ .bold = true };
    try lines.put_spaces(2, .{ .bg = bg });
    try put_ellipsized(lines, mark, .{ .fg = lines.palette.warning, .bg = bg, .mods = bold });
    try lines.fill_row(bg);
}

/// Text on a card row: a wrapped row starts at column 2, on the card surface.
fn put_card_run(lines: *Lines, bytes: []const u8, style: Style) !void {
    const bg = lines.palette.surface;
    try lines.put_run_with_wrap(.{ .bytes = bytes, .plain = style }, 2, "", style, bg);
}

/// The first lines that a waiting call writes, in the rows that the choices leave free.
fn put_request_content(
    lines: *Lines,
    head: *const App.OpenRequest,
    text_rows: u32,
    rows_max: u16,
) !void {
    if (head.content.len == 0) return;
    const bg = lines.palette.surface;
    const code_style: Style = .{ .fg = lines.palette.text, .bg = bg };
    const used: u32 = @intCast(lines.lines.items.len);
    const choices: u32 = switch (head.form()) {
        // Two rows of buttons on a narrow screen.
        .approval => 2,
        .select => select_rows(head, text_rows, rows_max),
        .questions, .confirm, .input, .editor => return,
    };
    // The row that counts the other lines, and the hint.
    const free = rows_max -| used -| choices -| 2;
    const shown = @min(head.content.len, free);
    for (head.content[0..shown]) |line| {
        try lines.put_spaces(2, .{ .bg = bg });
        try put_ellipsized(lines, line, code_style);
        try lines.fill_row(bg);
    }
    const more = head.content.len - shown + head.content_more;
    if (more == 0) return;
    var buffer: [48]u8 = undefined;
    const text = std.mem.print(&buffer, "… {d} more line{s}", .{
        more, if (more == 1) "" else "s",
    }) catch unreachable;
    try lines.put_spaces(2, .{ .bg = bg });
    try lines.put(text, .{ .fg = lines.palette.muted, .bg = bg }, false);
    try lines.fill_row(bg);
}

/// The card of the oldest open request, above the editor. Returns the cursor of an input.
fn layout_request(
    lines: *Lines,
    app: *App,
    head: *const App.OpenRequest,
    hits: ?*hit.HitMap,
    rows_max: u16,
) !?Position {
    const form = head.form();
    if (form == .questions) return layout_question(lines, app, head, hits, rows_max);
    const bg = lines.palette.surface;
    const text_style: Style = .{ .fg = lines.palette.text, .bg = bg };
    const dim_style: Style = .{ .fg = lines.palette.muted, .bg = bg, .mods = .{ .dim = true } };
    const kind_label: []const u8 = switch (head.kind) {
        .tool => "Approve tool",
        .command => "Approve command",
        .file_change => "Approve file change",
        .select => "Choose",
        .confirm => "Confirm",
        .input, .editor => "Answer",
    };
    var label_buffer: [64]u8 = undefined;
    const label = if (app.request_count > 1)
        std.mem.print(&label_buffer, "{s} · 1 of {d}", .{ kind_label, app.request_count }) catch
            kind_label
    else
        kind_label;
    const bold: cells.Mods = .{ .bold = true };
    const label_style: Style = .{ .fg = lines.palette.warning, .bg = bg, .mods = bold };
    try lines.put_rule(label, label_style, .{ .fg = lines.palette.border_focus, .bg = bg }, bg);
    const arena = lines.output.allocator;
    var text = Lines.init(arena, lines.width, lines.method, lines.depth, lines.palette);
    if (head.title.len > 0) {
        const title_style: Style = .{ .fg = lines.palette.strong, .bg = bg, .mods = bold };
        try put_request_text(&text, head.title, title_style);
    }
    if (head.reason.len > 0 and !std.mem.eql(u8, head.reason, head.message)) {
        try put_request_text(&text, head.reason, text_style);
    }
    if (head.message.len > 0) try put_request_text(&text, head.message, text_style);
    const used: u32 = @intCast(lines.lines.items.len);
    // A text with no row still has its mark: the user must not allow what the card hides.
    const text_rows: u32 = @intCast(text.lines.items.len);
    const below = request_rows_below(lines, app, head, text_rows, rows_max);
    const text_rows_max = @max(1, rows_max -| used -| below);
    try put_request_window(lines, &text, app, form, text_rows_max);
    try put_request_content(lines, head, text_rows, rows_max);
    var cursor: ?Position = null;
    const chosen_style: Style = .{
        .fg = lines.palette.strong,
        .bg = lines.palette.selection,
        .mods = .{ .bold = true, .selection = true },
    };
    const hover_chip_style: Style = .{
        .fg = lines.palette.strong,
        .bg = lines.palette.selection,
        .mods = .{ .underline = .single },
    };
    switch (form) {
        .approval => {
            const lead: u16 = if (lines.width > 4) 2 else 0;
            var decisions = head.decisions.iterator();
            var index: u32 = 0;
            var on_row: u32 = 0;
            while (decisions.next()) |decision| : (index += 1) {
                const chip = approval_label(decision);
                const chip_w = lines.measure(chip);
                const gap: u16 = if (on_row > 0) 2 else 0;
                if (on_row > 0 and lines.column + gap + lead + chip_w > lines.width) {
                    try lines.fill_row(bg);
                    on_row = 0;
                } else if (gap > 0) {
                    try lines.put("  ", .{ .bg = bg }, false);
                }
                const chosen = index == app.request_choice;
                // The mark keeps its two cells in every chip, so that a move shifts no text.
                if (lead > 0) try lines.put(if (chosen) "▸ " else "  ", label_style, false);
                const chip_row: u16 = @intCast(lines.lines.items.len);
                const chip_x0 = lines.column;
                const hovered = app.is_hovered(.{ .approval_chip = decision });
                const style = if (chosen)
                    chosen_style
                else if (hovered)
                    hover_chip_style
                else
                    text_style;
                try lines.put(chip, style, false);
                const chip_x1 = lines.column;
                if (hits) |hm| {
                    if (chip_x1 > chip_x0) {
                        hm.add(.{
                            .x = chip_x0,
                            .y = chip_row,
                            .w = chip_x1 - chip_x0,
                            .h = 1,
                        }, .{ .approval_chip = decision });
                    }
                }
                on_row += 1;
            }
            try lines.fill_row(bg);
        },
        .select => {
            const count = head.choice_count();
            const shown = select_rows(head, text_rows, rows_max);
            const first = app.request_choice -| (shown -| 1);
            for (first..@min(count, first + shown)) |index| {
                const idx_u32: u32 = @intCast(index);
                const row_y: u16 = @intCast(lines.lines.items.len);
                const chosen = index == app.request_choice;
                const hovered = app.is_hovered(.{ .select_option = idx_u32 });
                const style = if (chosen)
                    chosen_style
                else if (hovered)
                    hover_chip_style
                else
                    text_style;
                const row_bg = if (chosen or hovered) lines.palette.selection else bg;
                try lines.put(if (chosen) "▸ " else "  ", style, false);
                try lines.put(head.options[index], style, false);
                try lines.fill_row(row_bg);
                if (hits) |hm| {
                    hm.add(.{ .x = 0, .y = row_y, .w = lines.width, .h = 1 }, .{
                        .select_option = idx_u32,
                    });
                }
            }
        },
        .confirm => {
            try lines.put_spaces(2, .{ .bg = bg });
            const row_y: u16 = @intCast(lines.lines.items.len);
            const yes_hovered = app.is_hovered(.{ .confirm_choice = true });
            const no_hovered = app.is_hovered(.{ .confirm_choice = false });
            const yes_style = if (app.request_choice == 0)
                chosen_style
            else if (yes_hovered)
                hover_chip_style
            else
                text_style;
            const no_style = if (app.request_choice == 1)
                chosen_style
            else if (no_hovered)
                hover_chip_style
            else
                text_style;
            const yes_x0 = lines.column;
            try lines.put("[y] Yes", yes_style, false);
            const yes_x1 = lines.column;
            try lines.put("  ", .{ .bg = bg }, false);
            const no_x0 = lines.column;
            try lines.put("[n] No", no_style, false);
            const no_x1 = lines.column;
            try lines.fill_row(bg);
            if (hits) |hm| {
                if (yes_x1 > yes_x0) {
                    hm.add(.{
                        .x = yes_x0,
                        .y = row_y,
                        .w = yes_x1 - yes_x0,
                        .h = 1,
                    }, .{ .confirm_choice = true });
                }
                if (no_x1 > no_x0) {
                    hm.add(.{
                        .x = no_x0,
                        .y = row_y,
                        .w = no_x1 - no_x0,
                        .h = 1,
                    }, .{ .confirm_choice = false });
                }
            }
        },
        .input, .editor => cursor = try put_request_editor(lines, &app.request_editor, "> ", hits),
        .questions => unreachable,
    }
    const hint: []const u8 = switch (form) {
        .approval => "Enter: choose  Left/Right: move  Esc: cancel",
        .select => "Up/Down: move  Enter: choose  Esc: cancel",
        // The card of a question draws its own hint and returns before this.
        .questions => unreachable,
        .confirm => "Enter: choose  Left/Right: move  Esc: cancel",
        .input => "Enter: send  Esc: cancel",
        .editor => "Alt+Enter: send  Enter: new line  Esc: cancel",
    };
    try lines.put_spaces(2, .{ .bg = bg });
    try lines.put(hint, dim_style, false);
    const count = head.choice_count();
    if (form == .select and select_rows(head, text_rows, rows_max) < count) {
        var place_buffer: [32]u8 = undefined;
        const place = std.mem.print(&place_buffer, "  {d}/{d}", .{ app.request_choice + 1, count });
        try lines.put(place catch unreachable, dim_style, false);
    }
    try lines.fill_row(bg);
    return cursor;
}

/// The text field of a card, after `lead`. Returns the position of its cursor.
fn put_request_editor(
    lines: *Lines,
    editor: *const App.Editor,
    lead: []const u8,
    hits: ?*hit.HitMap,
) !?Position {
    const bg = lines.palette.surface;
    const text_style: Style = .{ .fg = lines.palette.text, .bg = bg };
    const accent: Style = .{ .fg = lines.palette.accent, .bg = bg, .mods = .{ .bold = true } };
    const input_y0: u16 = @intCast(lines.lines.items.len);
    var cursor: ?Position = null;
    var offset: usize = 0;
    var parts = std.mem.splitScalar(u8, editor.text(), '\n');
    for (0..editor.len + 1) |index| {
        const part = parts.next() orelse break;
        try lines.put(if (index == 0) lead else "  ", accent, false);
        if (offset <= editor.cursor and editor.cursor <= offset + part.len) {
            const cut = editor.cursor - offset;
            try put_card_run(lines, part[0..cut], text_style);
            var at_cursor = lines.position();
            if (at_cursor.x >= lines.width) {
                at_cursor = .{ .x = @min(2, lines.width -| 1), .y = at_cursor.y + 1 };
            }
            cursor = at_cursor;
            try put_card_run(lines, part[cut..], text_style);
        } else {
            try put_card_run(lines, part, text_style);
        }
        try lines.fill_row(bg);
        offset += part.len + 1;
    }
    const input_y1: u16 = @intCast(lines.lines.items.len);
    if (hits) |hm| {
        if (input_y1 > input_y0) {
            hm.add(.{
                .x = 0,
                .y = input_y0,
                .w = lines.width,
                .h = input_y1 - input_y0,
            }, .request_input_area);
        }
    }
    return cursor;
}

/// One row of text that ends with `…` when the row is too narrow for it.
fn put_ellipsized(lines: *Lines, text: []const u8, style: Style) !void {
    if (lines.column >= lines.width) return;
    if (lines.measure(text) <= lines.width - lines.column) return lines.put(text, style, false);
    try put_clipped(lines, text, style, lines.width - 1);
    try lines.put("…", style, false);
}

/// The rows that `put_card_run` fills with a text, counted to one past the limit, and the bytes
/// of the text that leave a cell for `…` in the last row of the limit.
const CardFit = struct { rows: u32, cut: usize };

/// Wraps `text` as `put_card_run` does after its two spaces, without drawing it.
fn card_fit(lines: *const Lines, text: []const u8, rows_max: u32) CardFit {
    const indent: u32 = 2;
    assert(rows_max > 0);
    // The question parser makes spaces of tabs, and the segmenter does not count a tab.
    assert(std.mem.findScalar(u8, text, '\t') == null);
    const wrap_width: u32 = lines.width -| lines.right_pad;
    var fit: CardFit = .{ .rows = 1, .cut = 0 };
    var column = indent;
    var segmenter: cells.Segmenter = .{ .text = text, .method = lines.method };
    for (0..text.len) |_| {
        const grapheme = segmenter.next() orelse break;
        if (grapheme.width > wrap_width -| indent) continue;
        if (column + grapheme.width > wrap_width) {
            fit.rows += 1;
            if (fit.rows > rows_max) break;
            column = indent;
        }
        column += grapheme.width;
        if (fit.rows < rows_max or column < wrap_width) fit.cut = segmenter.position;
    }
    return fit;
}

/// Wrapped card text in at most `rows_max` rows; a cut text ends with `…`.
fn put_card_rows(lines: *Lines, text: []const u8, style: Style, rows_max: u32) !void {
    const bg = lines.palette.surface;
    var left = rows_max;
    var parts = std.mem.splitScalar(u8, std.mem.trim(u8, text, " \r\n"), '\n');
    while (left > 0) {
        const part = parts.next() orelse return;
        const fit = card_fit(lines, part, left);
        const fits = fit.rows < left or (fit.rows == left and parts.peek() == null);
        try lines.put_spaces(2, .{ .bg = bg });
        if (fits) {
            try put_card_run(lines, part, style);
        } else {
            try put_card_run(lines, part[0..fit.cut], style);
            try lines.put("…", style, false);
        }
        try lines.fill_row(bg);
        left -|= fit.rows;
    }
}

/// The question of an `ask_user` card that shows now: its text, one row for each answer, the
/// keys. The rows of the answers always fit in `rows_max`; a long text gives way to them.
fn layout_question(
    lines: *Lines,
    app: *const App,
    head: *const App.OpenRequest,
    hits: ?*hit.HitMap,
    rows_max: u16,
) !?Position {
    const bg = lines.palette.surface;
    const bold: cells.Mods = .{ .bold = true };
    const strong_style: Style = .{ .fg = lines.palette.strong, .bg = bg, .mods = bold };
    const muted_style: Style = .{ .fg = lines.palette.muted, .bg = bg };
    const q = head.questions[app.request_question];
    const draft = &head.drafts[app.request_question];
    const place = head.question_place(app.request_question);

    var label_buffer: [64]u8 = undefined;
    var label: std.Io.Writer = .fixed(&label_buffer);
    label.writeAll("Question") catch unreachable;
    if (place.count > 1) label.print(" {d} of {d}", .{ place.number, place.count }) catch
        unreachable;
    if (app.request_count > 1) label.print(" · request 1 of {d}", .{app.request_count}) catch
        unreachable;
    const label_style: Style = .{ .fg = lines.palette.warning, .bg = bg, .mods = bold };
    const rule_style: Style = .{ .fg = lines.palette.border_focus, .bg = bg };
    try lines.put_rule(label.buffered(), label_style, rule_style, bg);

    const count = App.ask_row_count(q);
    // The rule, one row of text and the hint stay beside the answers.
    const shown: u32 = @min(count, REQUEST_OPTION_ROWS_MAX, @max(1, rows_max -| 3));
    var text_rows: u32 = @max(1, rows_max -| shown -| 2);
    if (q.header.len > 0 and text_rows > 1) {
        try lines.put_spaces(2, .{ .bg = bg });
        try put_ellipsized(lines, q.header, muted_style);
        try lines.fill_row(bg);
        text_rows -= 1;
    }
    const before: u32 = @intCast(lines.lines.items.len);
    // The marks stay: `__init__.py` and `src/**` are names, as in the labels of the answers.
    try put_card_rows(lines, q.question, strong_style, text_rows);
    text_rows -|= @as(u32, @intCast(lines.lines.items.len)) - before;
    if (q.why.len > 0) {
        try put_card_rows(lines, q.why, muted_style, @min(text_rows, REQUEST_WHY_ROWS_MAX));
    }

    var cursor: ?Position = null;
    const first = app.request_choice -| (shown - 1);
    for (first..@min(count, first + shown)) |index| {
        const row_index: u32 = @intCast(index);
        const row_y: u16 = @intCast(lines.lines.items.len);
        const chosen = row_index == app.request_choice;
        const row = App.ask_row(q, draft, row_index);
        if (row == .other and chosen) {
            cursor = try put_request_editor(lines, &app.request_editor, "▸ Other: ", hits);
            continue;
        }
        const filled = chosen or app.is_hovered(.{ .select_option = row_index });
        const row_bg = if (filled) lines.palette.selection else bg;
        const style: Style = .{
            .fg = if (filled) lines.palette.strong else lines.palette.text,
            .bg = row_bg,
            .mods = .{ .bold = chosen, .selection = chosen },
        };
        const note_style: Style = .{ .fg = lines.palette.muted, .bg = row_bg };
        try lines.put(if (chosen) "▸ " else "  ", style, false);
        switch (row) {
            .option => |option_index| {
                const option = q.options[option_index];
                const picked = client_file.ask.is_picked(draft, option_index);
                if (q.kind == .rank) {
                    var rank_buffer: [16]u8 = undefined;
                    const rank = std.mem.print(&rank_buffer, "{d}. ", .{row_index + 1}) catch
                        unreachable;
                    try lines.put(rank, style, false);
                } else if (q.multi) {
                    try lines.put(if (picked) "[x] " else "[ ] ", style, false);
                } else {
                    try lines.put(if (picked) "(x) " else "( ) ", style, false);
                }
                try put_ellipsized(lines, option.label, style);
                if (option.recommended) try put_ellipsized(lines, " (recommended)", note_style);
                if (option.description.len > 0) {
                    try put_ellipsized(lines, "  ", note_style);
                    try put_ellipsized(lines, option.description, note_style);
                }
            },
            .number => {
                var number_buffer: [128]u8 = undefined;
                var number: std.Io.Writer = .fixed(&number_buffer);
                client_file.ask.number_text(&number, q, draft.number) catch |err| switch (err) {
                    // A unit that is too long is cut at the buffer.
                    error.WriteFailed => {},
                };
                try put_ellipsized(lines, number.buffered(), style);
            },
            .other => {
                const typed = client_file.ask.custom(q, draft);
                try lines.put("Other: ", style, false);
                if (typed.len > 0) {
                    try put_ellipsized(lines, line_one(typed), style);
                } else try put_ellipsized(lines, "type an answer", note_style);
            },
            .decide => {
                try lines.put(if (draft.delegated) "(x) " else "( ) ", style, false);
                try put_ellipsized(lines, "You decide", style);
            },
        }
        try lines.fill_row(row_bg);
        if (hits) |hm| hm.add(.{ .x = 0, .y = row_y, .w = lines.width, .h = 1 }, .{
            .select_option = row_index,
        });
    }

    const dim_style: Style = .{ .fg = lines.palette.muted, .bg = bg, .mods = .{ .dim = true } };
    const keys: []const u8 = switch (App.ask_row(q, draft, app.request_choice)) {
        .option => if (q.kind == .rank)
            "Up/Down: move  Left/Right: reorder  Enter: done"
        else if (q.multi)
            "Up/Down: move  Space: check  Enter: done"
        else
            "Up/Down: move  Enter: choose",
        .number => "Left/Right: change  Enter: done",
        .other => "Type an answer  Enter: done",
        .decide => "Up/Down: move  Enter: choose",
    };
    try lines.put_spaces(2, .{ .bg = bg });
    try lines.put(keys, dim_style, false);
    if (place.count > 1) try lines.put("  Tab: next", dim_style, false);
    try lines.put("  Esc: cancel", dim_style, false);
    if (count > shown) {
        var place_buffer: [48]u8 = undefined;
        const rows = std.mem.print(&place_buffer, "  {d}/{d}", .{ app.request_choice + 1, count });
        try lines.put(rows catch unreachable, dim_style, false);
    }
    try lines.fill_row(bg);
    return cursor;
}

fn line_one(text: []const u8) []const u8 {
    return text[0 .. std.mem.findScalar(u8, text, '\n') orelse text.len];
}

/// The clock of a running turn, on the awake clock: the rule shows its activity.
const Running = struct { started_ms: i64, now_ms: i64, retry: ?timeline.Retry };

/// What the rule shows for a running turn: its activity, then the keys.
const BusyHint = struct {
    /// Without the activity, only its spinner frame stands before the keys.
    activity: bool = true,
    keys: []const u8,
};

/// The forms of the busy hint, from the longest to the shortest: the rule takes the first
/// that fits.
const BUSY_HINTS = [_]BusyHint{
    .{ .keys = " · Esc to interrupt · Enter queues · Alt+Enter steers" },
    .{ .keys = " · Esc stop · Enter queue · Alt+Enter steer" },
    .{ .keys = " · Enter queue · Alt+Enter steer" },
    .{ .activity = false, .keys = " Enter queue · Alt+Enter steer" },
    .{ .keys = "" },
};
/// The same while a card or the command list takes Enter first.
const BUSY_HINTS_UNFOCUSED = [_]BusyHint{
    .{ .keys = " · Esc to interrupt" },
    .{ .keys = "" },
};
/// The rule hint while editing a taken-back queued or steer message.
const EDIT_STEER_HINTS = [_]BusyHint{
    .{ .keys = " · Editing steer · Enter save · Esc cancel" },
    .{ .keys = " · Edit steer · Enter save · Esc cancel" },
    .{ .keys = " · Enter save · Esc cancel" },
    .{ .activity = false, .keys = " Enter save · Esc cancel" },
    .{ .keys = "" },
};
const EDIT_QUEUE_HINTS = [_]BusyHint{
    .{ .keys = " · Editing queued · Enter save · Esc cancel" },
    .{ .keys = " · Edit queued · Enter save · Esc cancel" },
    .{ .keys = " · Enter save · Esc cancel" },
    .{ .activity = false, .keys = " Enter save · Esc cancel" },
    .{ .keys = "" },
};

/// Writes the longest busy hint that fits in `columns`; the shortest when none fits.
fn write_busy_hint(
    lines: *const Lines,
    writer: *Writer,
    label: []const u8,
    focused: bool,
    editing_queue: ?wire.TurnMode,
    columns: u16,
) void {
    const hints: []const BusyHint = if (editing_queue) |edit_mode| switch (edit_mode) {
        .steer => &EDIT_STEER_HINTS,
        .queue => &EDIT_QUEUE_HINTS,
    } else if (focused) &BUSY_HINTS else &BUSY_HINTS_UNFOCUSED;
    const frame = label[0 .. std.mem.findScalar(u8, label, ' ') orelse label.len];
    for (hints, 1..) |hint, count| {
        const head = if (hint.activity) label else frame;
        const fits = lines.measure(head) +| lines.measure(hint.keys) <= columns;
        if (fits or count == hints.len) {
            buf_write(writer, head);
            buf_write(writer, hint.keys);
            return;
        }
    }
}
fn layout_editor_rule(
    lines: *Lines,
    focused: bool,
    running: ?Running,
    editing_queue: ?wire.TurnMode,
    /// The next try to reach a lost host; 0 while the link is up.
    link_try: u32,
    overflow_lines: usize,
    scroll_offset: u32,
) !void {
    const border_color = if (focused) lines.palette.border_focus else lines.palette.border;
    const rule_style: Style = .{ .fg = border_color };
    var tail_buf: [96]u8 = undefined;
    var tw: Writer = .fixed(&tail_buf);
    if (overflow_lines > 0) buf_print(&tw, " · ↑ {d} more", .{overflow_lines});
    if (scroll_offset > 0) buf_print(&tw, " · ↑ {d} lines · End", .{scroll_offset});
    const tail = tw.buffered();
    var label_buf: [activity.LABEL_BYTES_MAX + 176]u8 = undefined;
    var lw: Writer = .fixed(&label_buf);
    if (link_try > 0) {
        buf_print(&lw, "Disconnected, try {d}", .{link_try});
    } else if (running) |turn| {
        var act_buf: [activity.LABEL_BYTES_MAX]u8 = undefined;
        const act = activity.label(&act_buf, turn.started_ms, turn.now_ms, turn.retry);
        // `put_rule` puts two rule cells and a space before the label, and a space after it.
        const columns = lines.width -| 4 -| lines.measure(tail);
        write_busy_hint(lines, &lw, act, focused, editing_queue, columns);
    } else if (editing_queue) |edit_mode| {
        buf_write(&lw, switch (edit_mode) {
            .steer => "Editing steer · Enter save · Esc cancel",
            .queue => "Editing queued · Enter save · Esc cancel",
        });
    }
    buf_write(&lw, if (lw.end > 0) tail else std.mem.cutPrefix(u8, tail, " · ") orelse tail);
    const label = lw.buffered();
    const label_style: Style = if (link_try > 0)
        .{ .fg = lines.palette.warning, .mods = .{ .bold = true } }
    else if (editing_queue != null)
        .{ .fg = lines.palette.accent, .mods = .{ .bold = true } }
    else if (running != null)
        .{ .fg = lines.palette.tool, .mods = .{ .bold = true } }
    else if (scroll_offset > 0)
        .{ .fg = lines.palette.accent, .mods = .{ .bold = true } }
    else
        .{ .fg = lines.palette.muted, .mods = .{ .dim = true } };
    try lines.put_rule(label, label_style, rule_style, .default);
}

test "tui composer hint: each width shows whole keys, and the short form when narrow" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var app = App.init(testing.allocator, .{ .root = "/p", .cwd = "/p" }, "/p", "/home/u");
    defer app.deinit();
    const pal = theme.palette(app.theme_preset);
    const working: Running = .{ .started_ms = 0, .now_ms = 0, .retry = null };
    const long: Running = .{ .started_ms = 0, .now_ms = 3_599_000, .retry = null };
    const retry: Running = .{
        .started_ms = 0,
        .now_ms = 0,
        .retry = .{ .attempt = 2, .max = 10, .delay_ms = 500 },
    };
    const Case = struct {
        width: u16,
        turn: Running = working,
        focused: bool = true,
        scroll: u32 = 0,
        label: []const u8,
    };
    const cases = [_]Case{
        .{
            .width = 80,
            .label = "⠋ Working 0s · Esc to interrupt" ++ " · Enter queues · Alt+Enter steers",
        },
        .{
            .width = 80,
            .turn = long,
            .label = "⠋ Working 59m 59s · Esc to interrupt · Enter queues · Alt+Enter steers",
        },
        .{
            .width = 80,
            .turn = retry,
            .label = "⠋ Retrying (attempt 2 of 10) 0s" ++
                " · Esc stop · Enter queue · Alt+Enter steer",
        },
        .{
            .width = 80,
            .scroll = 5,
            .label = "⠋ Working 0s · Esc stop · Enter queue · Alt+Enter steer" ++
                " · ↑ 5 lines · End",
        },
        .{ .width = 60, .label = "⠋ Working 0s · Esc stop · Enter queue · Alt+Enter steer" },
        .{ .width = 50, .label = "⠋ Working 0s · Enter queue · Alt+Enter steer" },
        .{ .width = 40, .label = "⠋ Enter queue · Alt+Enter steer" },
        .{ .width = 30, .label = "⠋ Working 0s" },
        // An open card or the command list takes Enter first: the rule leaves out the send keys.
        .{ .width = 80, .focused = false, .label = "⠋ Working 0s · Esc to interrupt" },
    };
    for (cases) |case| {
        var rule = Lines.init(arena, case.width, .grapheme_cluster, .truecolor, pal);
        try layout_editor_rule(&rule, case.focused, case.turn, null, 0, 0, case.scroll);
        const start = try arena.print("── {s} ", .{case.label});
        const row = try test_strip_ansi(arena, rule.row_text(0));
        try testing.expectEqualStrings(start, row[0..@min(start.len, row.len)]);
        // The rest of the row is only the rule.
        try testing.expectEqualStrings("", std.mem.trim(u8, row[start.len..], "─"));
    }
    // From 35 columns up, no width loses or cuts a key.
    for (35..121) |width| {
        for ([_]Running{ working, long, retry }) |turn| {
            var rule = Lines.init(arena, @intCast(width), .grapheme_cluster, .truecolor, pal);
            try layout_editor_rule(&rule, true, turn, null, 0, 0, 0);
            const row = try test_strip_ansi(arena, rule.row_text(0));
            try testing.expect(std.mem.find(u8, row, " Enter queue") != null);
            try testing.expect(std.mem.find(u8, row, " · Alt+Enter steer") != null);
        }
    }
}

test "tui queue strip: delivery order, labels, selection by id, and 64 rows at 80x12" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var app = App.init(testing.allocator, .{ .root = "/p", .cwd = "/p" }, "/p", "/home/u");
    defer app.deinit();
    const pal = theme.palette(app.theme_preset);

    // Server sends queued before steer; delivery_order renders steers first.
    const mixed = [_]wire.QueueEntry{
        .{ .id = "q_1", .text = "Then run the tests", .mode = .queue },
        .{ .id = "q_2", .text = "Use the old parser", .mode = .steer },
        .{ .id = "q_3", .text = "Already handed off", .mode = .steer },
    };
    const handoffs = [_]App.QueueHandoff{ .waiting, .offered, .sent };
    try app.set_queue_with_handoff(&mixed, &handoffs);

    var rest = Lines.init(arena, 80, .grapheme_cluster, .truecolor, pal);
    try layout_queue(&rest, &app, 6);
    try testing.expectEqual(@as(usize, 4), rest.lines.items.len);
    const r0 = std.mem.trimEnd(u8, try test_strip_ansi(arena, rest.row_text(0)), " ");
    const r1 = std.mem.trimEnd(u8, try test_strip_ansi(arena, rest.row_text(1)), " ");
    const r2 = std.mem.trimEnd(u8, try test_strip_ansi(arena, rest.row_text(2)), " ");
    const r3 = std.mem.trimEnd(u8, try test_strip_ansi(arena, rest.row_text(3)), " ");
    try testing.expectEqualStrings("  [steer, not read] Use the old parser", r0);
    try testing.expectEqualStrings("  [steer, sent] Already handed off", r1);
    try testing.expectEqualStrings("  [queued] Then run the tests", r2);
    try testing.expectEqualStrings("  Alt+Up: select a message", r3);
    // Selection follows entry id across reordering and marks stale if removed externally.
    app.select_queue_strip();
    try testing.expectEqualStrings("q_1", app.queue_selected_id().?);
    const reordered = [_]wire.QueueEntry{
        .{ .id = "q_2", .text = "Use the old parser", .mode = .steer },
        .{ .id = "q_1", .text = "Then run the tests", .mode = .steer },
    };
    try app.set_queue_with_handoff(&reordered, &.{ .offered, .waiting });
    try testing.expectEqualStrings("q_1", app.queue_selected_id().?);
    try testing.expect(!app.queue_selection_stale);

    try app.set_queue_with_handoff(reordered[0..1], &.{.offered});
    try testing.expectEqualStrings("q_2", app.queue_selected_id().?);
    try testing.expect(app.queue_selection_stale);

    // 64 rows at 80x12 (strip budget = 5 rows): clean ellipsis truncation, no raw clip.
    var many: [App.QUEUE_ENTRIES_MAX]wire.QueueEntry = undefined;
    for (&many, 0..) |*slot, i| {
        const id = try std.fmt.allocPrint(arena, "q_{d}", .{i + 1});
        const text = if (i == 63)
            "Long queued prompt that exceeds eighty columns so the renderer must " ++
                "truncate it cleanly with an ellipsis instead of clipping raw text"
        else
            try std.fmt.allocPrint(arena, "Queued message number {d}", .{i + 1});
        slot.* = .{
            .id = id,
            .text = text,
            .mode = if (i < 2) .steer else .queue,
        };
    }
    app.clear_queue_selection();
    try app.set_queue(&many);

    var rest64 = Lines.init(arena, 80, .grapheme_cluster, .truecolor, pal);
    try layout_queue(&rest64, &app, 5);
    try testing.expectEqual(@as(usize, 4), rest64.lines.items.len);
    try testing.expectEqualStrings(
        "  +61 more · Alt+Up: select a message",
        std.mem.trimEnd(u8, try test_strip_ansi(arena, rest64.row_text(3)), " "),
    );

    // Fail-closed default: without server capability, move/mode hints stay hidden.
    try testing.expect(!app.queue_update_supported);
    app.select_queue_strip();
    var sel64_no_upd = Lines.init(arena, 80, .grapheme_cluster, .truecolor, pal);
    try layout_queue(&sel64_no_upd, &app, 5);
    try testing.expectEqualStrings(
        "  64/64 · Enter edit · x remove · Esc back",
        std.mem.trimEnd(u8, try test_strip_ansi(arena, sel64_no_upd.row_text(4)), " "),
    );

    app.queue_update_supported = true;
    var sel64 = Lines.init(arena, 80, .grapheme_cluster, .truecolor, pal);
    try layout_queue(&sel64, &app, 5);
    try testing.expectEqual(@as(usize, 5), sel64.lines.items.len);
    const last_row = std.mem.trimEnd(u8, try test_strip_ansi(arena, sel64.row_text(3)), " ");
    try testing.expect(std.mem.startsWith(u8, last_row, "> [queued] Long queued prompt"));
    try testing.expect(std.mem.endsWith(u8, last_row, "…"));
    try testing.expect(sel64.measure(last_row) <= 80);
    try testing.expectEqualStrings(
        "  64/64 · Enter edit · s send now · x remove · Alt+Up/Down move · Esc back",
        std.mem.trimEnd(u8, try test_strip_ansi(arena, sel64.row_text(4)), " "),
    );

    // Selected steer row omits `x remove`.
    app.clear_queue_selection();
    try app.set_queue_with_handoff(&.{
        .{ .id = "s_1", .text = "First steer", .mode = .steer },
        .{ .id = "s_2", .text = "Second steer", .mode = .steer },
    }, &.{ .waiting, .offered });
    app.select_queue_strip();
    var sel_steer = Lines.init(arena, 80, .grapheme_cluster, .truecolor, pal);
    try layout_queue(&sel_steer, &app, 5);
    try testing.expectEqualStrings(
        "  Enter edit · b back to queue · Alt+Up/Down move · Esc back",
        std.mem.trimEnd(u8, try test_strip_ansi(arena, sel_steer.row_text(2)), " "),
    );
}
/// The queued prompts the strip shows at most; a count stands for the older ones.
const QUEUE_ROWS_MAX = 3;
const QUEUE_SELECTED_ROWS_MAX = 8;

/// The strip over the editor: the newest queued prompts with their badge, then the key.
/// The images of the prompt, one row each, above its text; the last row counts those left out.
fn layout_attachments(lines: *Lines, attachments: *const Attachments, rows_max: u16) !void {
    assert(rows_max > 0);
    const list = attachments.items();
    const shown = if (list.len <= rows_max) list.len else rows_max - 1;
    var buffer: [Attachments.NAME_BYTES_MAX + 96]u8 = undefined;
    for (list[0..shown], 1..) |item, number| {
        const label = std.mem.print(&buffer, "  [Image #{d}] ", .{number}) catch unreachable;
        try lines.put(label, .{ .fg = lines.palette.accent, .mods = .{ .bold = true } }, false);
        const detail = std.mem.print(&buffer, "{s} · {s} · {d}×{d} · {d} KB", .{
            item.name,
            graphics.type_name(item.mime),
            item.size.w,
            item.size.h,
            std.math.divCeil(u32, item.bytes, 1024) catch unreachable,
        }) catch unreachable;
        try lines.put(detail, .{ .fg = lines.palette.muted }, false);
        if (number == list.len and lines.column + ATTACH_HINT.len <= lines.width) {
            try lines.put(ATTACH_HINT, lines.s_dim(), false);
        }
        try lines.newline();
    }
    if (shown < list.len) {
        const more = std.mem.print(&buffer, "  +{d} more images", .{
            list.len - shown,
        }) catch unreachable;
        try lines.put(more, lines.s_dim(), false);
        try lines.newline();
    }
}

fn put_queue_text(lines: *Lines, text: []const u8, style: Style) !void {
    if (lines.column >= lines.width) return;
    const cut = std.mem.cutScalar(u8, text, '\n');
    const first = if (cut) |parts| parts[0] else text;
    const has_more = if (cut) |parts| parts[1].len > 0 else false;
    if (!has_more) {
        try put_ellipsized(lines, first, style);
        return;
    }
    const avail = lines.width - lines.column;
    if (lines.measure(first) + 2 <= avail) {
        try lines.put(first, style, false);
        try lines.put(" …", style, false);
        return;
    }
    try put_clipped(lines, first, style, lines.width - 1);
    try lines.put("…", style, false);
}

fn layout_queue(lines: *Lines, app: *App, max_rows: u16) !void {
    assert(app.queue.len > 0);
    assert(max_rows > 0);
    var order_buf: [App.QUEUE_ENTRIES_MAX]u32 = undefined;
    const order = client_file.queue_order.delivery_order(app.queue, &order_buf);
    const sel_idx = app.queue_selected_order_index(order);

    const hint_rows: u16 = @intFromBool(max_rows > 1);
    const rows_cap: usize = if (sel_idx != null) QUEUE_SELECTED_ROWS_MAX else QUEUE_ROWS_MAX;
    const shown = @min(order.len, rows_cap, max_rows - hint_rows);
    var start: usize = 0;
    if (sel_idx) |sel| {
        start = @min(app.queue_scroll, order.len - shown);
        if (sel < start) start = sel;
        if (sel >= start + shown) start = sel + 1 - shown;
        app.queue_scroll = start;
    }

    for (order[start .. start + shown], start..) |raw, order_pos| {
        const entry = app.queue[raw];
        const handoff = app.queue_handoff_of(raw);
        const is_sel = sel_idx != null and sel_idx.? == order_pos;
        const bg: Color = if (is_sel) lines.palette.selection else .default;
        const sel_mod = is_sel;

        const lead_style: Style = if (is_sel)
            .{ .fg = lines.palette.accent, .bg = bg, .mods = .{ .bold = true, .selection = true } }
        else
            .{};
        try put_ellipsized(lines, if (is_sel) "> " else "  ", lead_style);

        const badge: []const u8, const badge_fg: Color, const badge_dim: bool =
            switch (entry.mode) {
                .steer => switch (handoff) {
                    .sent => .{ "[steer, sent] ", lines.palette.muted, true },
                    .waiting, .offered => .{
                        "[steer, not read] ",
                        lines.palette.tool,
                        false,
                    },
                },
                .queue => .{ "[queued] ", lines.palette.accent, false },
            };
        const badge_style: Style = .{
            .fg = badge_fg,
            .bg = bg,
            .mods = .{ .bold = !badge_dim, .dim = badge_dim, .selection = sel_mod },
        };
        try put_ellipsized(lines, badge, badge_style);

        if (entry.image_count > 0) {
            var count_buffer: [32]u8 = undefined;
            const plural = if (entry.image_count == 1) "" else "s";
            const count = std.mem.print(&count_buffer, "[{d} image{s}] ", .{
                entry.image_count, plural,
            }) catch unreachable;
            try put_ellipsized(lines, count, .{
                .fg = lines.palette.muted,
                .bg = bg,
                .mods = .{ .selection = sel_mod },
            });
        }

        const text_style: Style = if (is_sel)
            .{ .fg = lines.palette.strong, .bg = bg, .mods = .{ .bold = true, .selection = true } }
        else
            lines.s_normal();
        try put_queue_text(lines, entry.text, text_style);
        try lines.fill_row(bg);
    }

    if (hint_rows == 0) return;
    var buffer: [160]u8 = undefined;
    const hint = blk: {
        if (sel_idx) |sel| {
            const raw = order[sel];
            const entry = app.queue[raw];
            const handoff = app.queue_handoff_of(raw);
            if (entry.mode == .steer and handoff == .sent) {
                if (order.len > shown) {
                    break :blk std.mem.print(
                        &buffer,
                        "  {d}/{d} · Sent to the agent · Esc back",
                        .{ sel + 1, order.len },
                    ) catch "  Sent to the agent · Esc back";
                }
                break :blk "  Sent to the agent · Esc back";
            }
            var mode_count: usize = 0;
            for (app.queue, 0..) |e, idx| {
                if (e.mode != entry.mode) continue;
                if (e.mode == .steer and app.queue_handoff_of(idx) == .sent) continue;
                mode_count += 1;
            }
            const can_move = app.queue_update_supported and mode_count >= 2;
            const actions: []const u8 = switch (entry.mode) {
                .queue => if (app.queue_update_supported)
                    (if (can_move)
                        "Enter edit · s send now · x remove · Alt+Up/Down move · Esc back"
                    else
                        "Enter edit · s send now · x remove · Esc back")
                else
                    "Enter edit · x remove · Esc back",
                .steer => if (app.queue_update_supported)
                    (if (can_move)
                        "Enter edit · b back to queue · Alt+Up/Down move · Esc back"
                    else
                        "Enter edit · b back to queue · Esc back")
                else
                    "Enter edit · Esc back",
            };
            if (order.len > shown) {
                break :blk std.mem.print(&buffer, "  {d}/{d} · {s}", .{
                    sel + 1, order.len, actions,
                }) catch actions;
            }
            break :blk std.mem.print(&buffer, "  {s}", .{actions}) catch actions;
        }
        const hidden = order.len - shown;
        if (hidden > 0) {
            break :blk std.mem.print(&buffer, "  +{d} more · Alt+Up: select a message", .{
                hidden,
            }) catch "  Alt+Up: select a message";
        }
        break :blk "  Alt+Up: select a message";
    };
    try put_ellipsized(lines, hint, lines.s_dim());
    try lines.newline();
}

fn overlay_margin(width: u16) u16 {
    return if (width > 6) 2 else 0;
}

fn overlay_sel_style(lines: *const Lines) Style {
    return .{
        .fg = lines.palette.strong,
        .bg = lines.palette.selection,
        .mods = .{ .bold = true, .selection = true },
    };
}

fn overlay_sel_dim(lines: *const Lines) Style {
    return .{
        .fg = lines.palette.muted,
        .bg = lines.palette.selection,
        .mods = .{ .selection = true },
    };
}

fn overlay_rule(lines: *Lines, margin: u16) !void {
    if (margin > 0) try lines.put_spaces(margin, .{});
    const rule_w = lines.width -| (margin * 2);
    try lines.put_repeat("─", rule_w, .{ .fg = lines.palette.border });
    try lines.newline();
}

fn overlay_footer(
    lines: *Lines,
    margin: u16,
    hint: []const u8,
    notice: []const u8,
    add_blank: bool,
) !void {
    if (add_blank) try lines.newline();
    if (margin > 0) try lines.put_spaces(margin, .{});
    try lines.put(hint, lines.s_dim(), false);
    try lines.newline();
    if (notice.len > 0) {
        if (margin > 0) try lines.put_spaces(margin, .{});
        try lines.put(notice, .{ .fg = lines.palette.warning }, false);
        try lines.newline();
    }
}

fn settings_hint(tab: popup.SettingsTab, editing: bool, inner_w: u16) []const u8 {
    if (editing) {
        return if (inner_w >= 24) "Enter save · Esc cancel" else "Enter · Esc";
    }
    return switch (tab) {
        .general, .model => if (inner_w >= 46)
            "Tab switch · ↑↓ move · Enter edit · Esc close"
        else
            "Tab · ↑↓ · Enter · Esc",
        .policy, .sandbox => if (inner_w >= 66)
            "Tab switch · ↑↓ move · Enter edit · s scope · a/x rule · Esc close"
        else if (inner_w >= 55)
            "Tab switch · ↑↓ move · Enter edit · s scope · Esc close"
        else
            "Tab · ↑↓ · Enter · s · Esc",
        .account => if (inner_w >= 62)
            "Tab switch · ↑↓ move · Enter login/key · r refresh · Esc close"
        else if (inner_w >= 52)
            "Tab switch · ↑↓ move · Enter edit · r refresh · Esc"
        else
            "Tab · ↑↓ · Enter · r · Esc",
    };
}

const RowHighlight = enum {
    normal,
    hovered,
    selected,

    fn from(chosen: bool, is_hovered: bool) RowHighlight {
        if (chosen) return .selected;
        if (is_hovered) return .hovered;
        return .normal;
    }
};

fn overlay_hover_style(lines: *const Lines) Style {
    return .{
        .fg = lines.palette.strong,
        .bg = lines.palette.surface,
    };
}

fn overlay_hover_dim(lines: *const Lines) Style {
    return .{
        .fg = lines.palette.text,
        .bg = lines.palette.surface,
        .mods = .{ .dim = true },
    };
}

fn put_settings_tab_bar(
    lines: *Lines,
    app: *App,
    margin: u16,
    active: popup.SettingsTab,
) !void {
    const inner_w = lines.width -| (margin * 2);
    const compact = inner_w < 54;
    const row_y: u16 = @intCast(lines.lines.items.len);
    if (margin > 0) try lines.put_spaces(margin, .{});
    for (std.enums.values(popup.SettingsTab), 0..) |tab, i| {
        if (i > 0) try lines.put(if (compact) " " else "  ", lines.s_dim(), false);
        const name = if (compact) tab.short_label() else tab.label();
        const start_x = lines.column;
        const hovered = app.is_hovered(.{ .settings_tab = tab });
        var buf: [24]u8 = undefined;
        if (tab == active) {
            const text = std.mem.print(&buf, "[{d} {s}]", .{ tab.number(), name }) catch name;
            try lines.put(text, .{
                .fg = lines.palette.accent,
                .bg = if (hovered) lines.palette.surface else .default,
                .mods = .{ .bold = true, .underline = if (hovered) .single else .none },
            }, false);
        } else {
            const text = std.mem.print(&buf, "{d} {s}", .{ tab.number(), name }) catch name;
            const tab_style: Style = if (hovered) .{
                .fg = lines.palette.strong,
                .bg = lines.palette.surface,
                .mods = .{ .underline = .single },
            } else lines.s_dim();
            try lines.put(text, tab_style, false);
        }
        const end_x = lines.column;
        if (end_x > start_x) {
            app.hit_map.add(.{
                .x = start_x,
                .y = row_y,
                .w = end_x - start_x,
                .h = 1,
            }, .{ .settings_tab = tab });
        }
    }
    try lines.newline();
}

fn put_kv_row(
    lines: *Lines,
    margin: u16,
    state: RowHighlight,
    label: []const u8,
    label_w: u16,
    value: []const u8,
    value_fg: ?Color,
    value_bold: bool,
    meta: []const u8,
) !void {
    const chosen = state == .selected;
    const bg: Color = switch (state) {
        .selected => lines.palette.selection,
        .hovered => lines.palette.surface,
        .normal => .default,
    };
    const label_s: Style = switch (state) {
        .selected => overlay_sel_style(lines),
        .hovered => overlay_hover_style(lines),
        .normal => lines.s_normal(),
    };
    const dim_s: Style = switch (state) {
        .selected => overlay_sel_dim(lines),
        .hovered => overlay_hover_dim(lines),
        .normal => lines.s_dim(),
    };
    const val_s: Style = .{
        .fg = value_fg orelse (if (state != .normal) lines.palette.strong else lines.palette.text),
        .bg = bg,
        .mods = .{ .bold = chosen or value_bold, .selection = chosen },
    };
    if (margin > 0) try lines.put_spaces(margin, .{ .bg = bg });
    try lines.put(if (chosen) "▸ " else "  ", label_s, false);
    const start_col = lines.column;
    try lines.put(label, label_s, false);
    const used = lines.column -| start_col;
    const pad: u16 = if (label_w > used) label_w - used else 2;
    try lines.put_spaces(pad, .{ .bg = bg });
    try lines.put(value, val_s, false);
    if (meta.len > 0) {
        try lines.put("  ", dim_s, false);
        try lines.put(meta, dim_s, false);
    }
    try lines.fill_row(bg);
}

fn format_layer_meta(buf: *[32]u8, layer: popup.AccessPopup.Layer) []const u8 {
    return if (layer == .default) "" else (std.mem.print(buf, "({s})", .{layer.label()}) catch "");
}

fn layout_settings_overlay(lines: *Lines, app: *App, height: u16) !?Position {
    const margin = overlay_margin(lines.width);
    const inner_w = lines.width -| (margin * 2);
    const ov = &app.settings_overlay;
    const ap = &ov.access;
    const eff = ap.combine_layers();
    var cursor: ?Position = null;

    // Row 0: crisp tab bar with active accent highlight.
    app.hit_map.add(.{ .x = 0, .y = 0, .w = lines.width, .h = height }, .settings_overlay_area);
    try put_settings_tab_bar(lines, app, margin, ov.tab);
    // Row 1: separator rule.
    try overlay_rule(lines, margin);
    const spacious = height >= 9;
    if (spacious) try lines.newline();

    // Contextual status banner on Policy, Sandbox, and Account tabs.
    var banner_rows: u16 = 0;
    switch (ov.tab) {
        .policy => {
            banner_rows = 1;
            if (margin > 0) try lines.put_spaces(margin, .{});
            if (eff.policy_enabled == .on) {
                try lines.put("Policy ON", .{
                    .fg = lines.palette.success,
                    .mods = .{ .bold = true },
                }, false);
                var bbuf: [96]u8 = undefined;
                const detail = std.mem.print(
                    &bbuf,
                    "  (default: {s}, {s})",
                    .{ eff.policy_default.wire_str(), eff.policy_enabled_from.label() },
                ) catch "";
                try lines.put(detail, lines.s_dim(), false);
            } else {
                try lines.put("Policy OFF", .{
                    .fg = lines.palette.muted,
                    .mods = .{ .bold = true },
                }, false);
                const suffix = if (inner_w >= 54)
                    "  (fast default · tool calls not gated)"
                else
                    "  (fast default)";
                try lines.put(suffix, lines.s_dim(), false);
            }
            try lines.newline();
        },
        .sandbox => {
            banner_rows = 1;
            if (margin > 0) try lines.put_spaces(margin, .{});
            if (eff.sandbox == .on) {
                try lines.put("OS Sandbox ON", .{
                    .fg = lines.palette.success,
                    .mods = .{ .bold = true },
                }, false);
                var bbuf: [112]u8 = undefined;
                const detail = std.mem.print(
                    &bbuf,
                    "  ({s}, net {s}, {s})",
                    .{
                        eff.sandbox_level.wire_str(),
                        eff.sandbox_net.wire_str(),
                        eff.sandbox_from.label(),
                    },
                ) catch "";
                try lines.put(detail, lines.s_dim(), false);
            } else {
                try lines.put("OS Sandbox OFF", .{
                    .fg = lines.palette.muted,
                    .mods = .{ .bold = true },
                }, false);
                try lines.put("  (fast default)", lines.s_dim(), false);
            }
            try lines.newline();
        },
        .account => {
            banner_rows = 1;
            const prov = app.provider_name();
            if (margin > 0) try lines.put_spaces(margin, .{});
            try lines.put("Provider: ", lines.s_dim(), false);
            try lines.put(if (prov.len > 0) prov else "(none)", lines.s_bold(), false);
            try lines.put("  ", lines.s_dim(), false);
            if (app.login_pending or ov.providers.signin_phase == .waiting) {
                try lines.put("Waiting for sign-in…", .{
                    .fg = lines.palette.warning,
                    .mods = .{ .bold = true },
                }, false);
            } else if (ov.providers.find(prov)) |entry| {
                const ok = entry.key != .none;
                try lines.put(entry.status_label(), .{
                    .fg = if (ok) lines.palette.success else lines.palette.danger,
                    .mods = .{ .bold = true },
                }, false);
            } else if (app.status.no_key) {
                try lines.put("Missing key", .{
                    .fg = lines.palette.danger,
                    .mods = .{ .bold = true },
                }, false);
            } else if (prov.len > 0) {
                try lines.put("Ready", .{
                    .fg = lines.palette.success,
                    .mods = .{ .bold = true },
                }, false);
            } else {
                try lines.put("No active model", lines.s_dim(), false);
            }
            try lines.newline();

            if (app.login_pending or ov.providers.signin_phase == .waiting) {
                banner_rows += 1;
                if (margin > 0) try lines.put_spaces(margin, .{});
                if (app.login_url().len > 0) {
                    try lines.put("Open URL: ", .{ .fg = lines.palette.warning }, false);
                    try lines.put(app.login_url(), .{
                        .fg = lines.palette.accent,
                        .mods = .{ .bold = true },
                    }, false);
                } else if (app.login_message().len > 0) {
                    try lines.put(app.login_message(), .{ .fg = lines.palette.warning }, false);
                } else if (ov.providers.signin_message().len > 0) {
                    try lines.put(
                        ov.providers.signin_message(),
                        .{ .fg = lines.palette.warning },
                        false,
                    );
                } else {
                    try lines.put(
                        "Complete sign-in in browser, then press r to refresh",
                        .{ .fg = lines.palette.warning },
                        false,
                    );
                }
                try lines.newline();
            } else if (ov.providers.signin_phase == .failed and
                (app.login_message().len > 0 or ov.providers.signin_message().len > 0))
            {
                banner_rows += 1;
                if (margin > 0) try lines.put_spaces(margin, .{});
                const reason = if (app.login_message().len > 0)
                    app.login_message()
                else
                    ov.providers.signin_message();
                try lines.put("Auth error: ", .{ .fg = lines.palette.danger }, false);
                try lines.put(reason, .{ .fg = lines.palette.danger }, false);
                try lines.newline();
            }
        },
        .general, .model => {},
    }

    if (ov.editing) |target| {
        if (margin > 0) try lines.put_spaces(margin, .{});
        switch (target) {
            .policy_rule => |list| {
                try lines.put("Add to ", lines.s_bold(), false);
                try lines.put(list.label(), lines.s_bold(), false);
                try lines.put(" (", lines.s_dim(), false);
                try lines.put(popup.AccessPopup.scope_label(ap.scope), lines.s_dim(), false);
                try lines.put("): ", lines.s_dim(), false);
            },
            .net_allow => {
                try lines.put("Add to net_allow (", lines.s_bold(), false);
                try lines.put(popup.AccessPopup.scope_label(ap.scope), lines.s_dim(), false);
                try lines.put("): ", lines.s_dim(), false);
            },
            .provider_key => |idx| {
                const entry = if (idx < ov.providers.count)
                    ov.providers.entries[idx]
                else
                    popup.SettingsOverlay.ProviderEntry{};
                try lines.put("Set ", lines.s_bold(), false);
                try lines.put(
                    if (entry.key_env().len > 0) entry.key_env() else entry.name(),
                    lines.s_bold(),
                    false,
                );
                try lines.put(": ", lines.s_dim(), false);
            },
        }
        const text = ov.input_text();
        const cut = @min(ov.input_cursor, text.len);
        if (target.is_secret()) {
            const before_n: u16 = @intCast(@min(cut, 32));
            const after_n: u16 = @intCast(@min(text.len - cut, 32));
            try lines.put_repeat("•", before_n, lines.s_normal());
            cursor = lines.position();
            try lines.put_repeat("•", after_n, lines.s_normal());
        } else {
            try lines.put(text[0..cut], lines.s_normal(), false);
            cursor = lines.position();
            try lines.put(text[cut..], lines.s_normal(), false);
        }
        try lines.newline();
    }

    const notice = app.notice();
    const edit_rows: u16 = @intFromBool(ov.editing != null);
    const chrome: u16 = 2 + banner_rows + edit_rows +
        (if (spacious) @as(u16, 2) else 0) + 1 + @intFromBool(notice.len > 0);
    const page: u16 = height -| chrome;
    app.page_rows = @max(1, page);
    const total = ov.row_count();
    const label_w: u16 = if (inner_w >= 54) 20 else if (inner_w >= 38) 16 else 12;

    if (page > 0 and total > 0) {
        const scroll_ptr = ov.current_scroll_ptr();
        const sel = ov.current_selected();
        popup.adjust_scroll(scroll_ptr, sel, total, page);
        const first = scroll_ptr.*;
        const last = @min(total, first + page);
        for (first..last) |idx_usize| {
            const idx: u32 = @intCast(idx_usize);
            const row_y: u16 = @intCast(lines.lines.items.len);
            const chosen = idx == sel;
            const hovered = app.is_hovered(.{ .settings_row = idx });
            const row_state = RowHighlight.from(chosen, hovered);
            const bg: Color = switch (row_state) {
                .selected => lines.palette.selection,
                .hovered => lines.palette.surface,
                .normal => .default,
            };
            const style: Style = switch (row_state) {
                .selected => overlay_sel_style(lines),
                .hovered => overlay_hover_style(lines),
                .normal => lines.s_normal(),
            };
            const dim_s: Style = switch (row_state) {
                .selected => overlay_sel_dim(lines),
                .hovered => overlay_hover_dim(lines),
                .normal => lines.s_dim(),
            };
            switch (ov.row_at(idx)) {
                .general => |grow| {
                    var mbuf: [32]u8 = undefined;
                    switch (grow) {
                        .mode => {
                            const val = app.setting_value(.mode);
                            const fg: ?Color = if (app.is_full_mode())
                                lines.palette.warning
                            else
                                null;
                            try put_kv_row(
                                lines,
                                margin,
                                row_state,
                                grow.label(),
                                label_w,
                                val,
                                fg,
                                app.is_full_mode(),
                                format_layer_meta(&mbuf, ov.general.mode_layer),
                            );
                        },
                        .theme => try put_kv_row(
                            lines,
                            margin,
                            row_state,
                            grow.label(),
                            label_w,
                            @tagName(app.theme_preset),
                            null,
                            false,
                            format_layer_meta(&mbuf, ov.general.theme_layer),
                        ),
                        .thinking => try put_kv_row(
                            lines,
                            margin,
                            row_state,
                            grow.label(),
                            label_w,
                            app.setting_value(.effort),
                            null,
                            false,
                            format_layer_meta(&mbuf, ov.general.thinking_layer),
                        ),
                        .show_thinking => try put_kv_row(
                            lines,
                            margin,
                            row_state,
                            grow.label(),
                            label_w,
                            if (app.thinking_shown) "expanded" else "compact",
                            if (app.thinking_shown) lines.palette.success else lines.palette.muted,
                            false,
                            "(Ctrl+T)",
                        ),
                        .tools_expanded => try put_kv_row(
                            lines,
                            margin,
                            row_state,
                            grow.label(),
                            label_w,
                            if (app.tools_expanded) "expanded" else "compact",
                            if (app.tools_expanded) lines.palette.success else lines.palette.muted,
                            false,
                            "(Ctrl+O)",
                        ),
                        .codemode_stream => {
                            const s_idx = status_file.setting_index("codemode_stream");
                            const val = if (s_idx) |si|
                                app.status.value_name(si) orelse "on"
                            else
                                "on";
                            try put_kv_row(
                                lines,
                                margin,
                                row_state,
                                grow.label(),
                                label_w,
                                val,
                                null,
                                false,
                                format_layer_meta(&mbuf, ov.general.codemode_stream_layer),
                            );
                        },
                        .search => {
                            const s_idx = status_file.setting_index("search");
                            const val = if (s_idx) |si|
                                app.status.value_name(si) orelse "fff"
                            else
                                "fff";
                            try put_kv_row(
                                lines,
                                margin,
                                row_state,
                                grow.label(),
                                label_w,
                                val,
                                null,
                                false,
                                format_layer_meta(&mbuf, ov.general.search_layer),
                            );
                        },
                        .test_reuse => try put_kv_row(
                            lines,
                            margin,
                            row_state,
                            grow.label(),
                            label_w,
                            ov.general.test_reuse.wire_str(),
                            if (ov.general.test_reuse == .on)
                                lines.palette.success
                            else
                                lines.palette.muted,
                            false,
                            format_layer_meta(&mbuf, ov.general.test_reuse_layer),
                        ),
                        .keep_awake => try put_kv_row(
                            lines,
                            margin,
                            row_state,
                            grow.label(),
                            label_w,
                            ov.general.keep_awake.wire_str(),
                            null,
                            false,
                            "(global)",
                        ),
                        .session_start => try put_kv_row(
                            lines,
                            margin,
                            row_state,
                            grow.label(),
                            label_w,
                            ov.general.session_start.wire_str(),
                            null,
                            false,
                            "(global)",
                        ),
                        .grammar_offer => try put_kv_row(
                            lines,
                            margin,
                            row_state,
                            grow.label(),
                            label_w,
                            ov.general.grammar_offer.wire_str(),
                            null,
                            false,
                            "(global)",
                        ),
                    }
                },
                .model => |mrow| {
                    var mbuf: [32]u8 = undefined;
                    switch (mrow) {
                        .model => {
                            const cur = app.setting_value(.model);
                            try put_kv_row(
                                lines,
                                margin,
                                row_state,
                                mrow.label(),
                                label_w,
                                if (cur.len > 0) cur else "(none)",
                                lines.palette.strong,
                                true,
                                "[Enter: pick]",
                            );
                        },
                        .provider => {
                            const prov = app.provider_name();
                            const badge: []const u8 = if (app.login_pending)
                                "waiting · [Enter: Account]"
                            else if (ov.providers.find(prov)) |e|
                                e.status_label()
                            else if (app.status.no_key)
                                "missing key · [Enter: Account]"
                            else
                                "[Enter: Account]";
                            const fg: ?Color = if (app.status.no_key)
                                lines.palette.danger
                            else if (app.login_pending)
                                lines.palette.warning
                            else
                                lines.palette.accent;
                            try put_kv_row(
                                lines,
                                margin,
                                row_state,
                                mrow.label(),
                                label_w,
                                if (prov.len > 0) prov else "(none)",
                                fg,
                                false,
                                badge,
                            );
                        },
                        .thinking => try put_kv_row(
                            lines,
                            margin,
                            row_state,
                            mrow.label(),
                            label_w,
                            app.setting_value(.effort),
                            null,
                            false,
                            format_layer_meta(&mbuf, ov.general.thinking_layer),
                        ),
                        .effort_escalate => try put_kv_row(
                            lines,
                            margin,
                            row_state,
                            mrow.label(),
                            label_w,
                            ov.general.effort_escalate.wire_str(),
                            null,
                            false,
                            format_layer_meta(&mbuf, ov.general.effort_escalate_layer),
                        ),
                        .fast_mode => try put_kv_row(
                            lines,
                            margin,
                            row_state,
                            mrow.label(),
                            label_w,
                            if (ov.general.fast_mode) "on" else "off",
                            if (ov.general.fast_mode)
                                lines.palette.warning
                            else
                                lines.palette.muted,
                            ov.general.fast_mode,
                            format_layer_meta(&mbuf, ov.general.fast_mode_layer),
                        ),
                        .thinking_display => try put_kv_row(
                            lines,
                            margin,
                            row_state,
                            mrow.label(),
                            label_w,
                            ov.general.thinking_display.wire_str(),
                            if (ov.general.thinking_display == .omitted)
                                lines.palette.muted
                            else
                                lines.palette.accent,
                            ov.general.thinking_display != .omitted,
                            format_layer_meta(&mbuf, ov.general.thinking_display_layer),
                        ),
                        .tools_mode => {
                            const all = app.tools_mode_all();
                            try put_kv_row(
                                lines,
                                margin,
                                row_state,
                                mrow.label(),
                                label_w,
                                if (all) "all" else "codemode",
                                if (all) lines.palette.warning else lines.palette.success,
                                all,
                                if (all)
                                    "[tools:all]"
                                else
                                    format_layer_meta(&mbuf, ov.general.tools_mode_layer),
                            );
                        },
                        .codemode_preferred => try put_kv_row(
                            lines,
                            margin,
                            row_state,
                            mrow.label(),
                            label_w,
                            if (ov.general.codemode_preferred) "true" else "false",
                            null,
                            false,
                            format_layer_meta(&mbuf, ov.general.codemode_preferred_layer),
                        ),
                        .fallback => {
                            const fb = ov.general.fallback();
                            try put_kv_row(
                                lines,
                                margin,
                                row_state,
                                mrow.label(),
                                label_w,
                                if (fb.len > 0) fb else "none",
                                if (fb.len > 0) null else lines.palette.muted,
                                false,
                                if (fb.len > 0) "[x: clear]" else "",
                            );
                        },
                    }
                },
                .scope => {
                    if (margin > 0) try lines.put_spaces(margin, .{ .bg = bg });
                    try lines.put(if (chosen) "▸ " else "  ", style, false);
                    const start_col = lines.column;
                    try lines.put("Scope", style, false);
                    const used = lines.column -| start_col;
                    try lines.put_spaces(if (label_w > used) label_w - used else 2, .{ .bg = bg });
                    for ([_]wire.WriteScope{ .global, .project, .session }) |sc| {
                        if (sc == ap.scope) {
                            const active_s: Style = .{
                                .fg = lines.palette.accent,
                                .bg = bg,
                                .mods = .{ .bold = true, .selection = chosen },
                            };
                            try lines.put("[", active_s, false);
                            try lines.put(popup.AccessPopup.scope_label(sc), active_s, false);
                            try lines.put("] ", active_s, false);
                        } else {
                            try lines.put(popup.AccessPopup.scope_label(sc), dim_s, false);
                            try lines.put(" ", dim_s, false);
                        }
                    }
                    if (inner_w >= 64) {
                        try lines.put("(", dim_s, false);
                        try lines.put(popup.AccessPopup.scope_storage(ap.scope), dim_s, false);
                        try lines.put(")", dim_s, false);
                    }
                    try lines.fill_row(bg);
                },
                .scalar => |skey| {
                    const scoped = ap.scoped_scalar_text(ap.scope, skey);
                    const eff_word: []const u8 = switch (skey) {
                        .policy_enabled => eff.policy_enabled.wire_str(),
                        .policy_default => eff.policy_default.wire_str(),
                        .sandbox => eff.sandbox.wire_str(),
                        .sandbox_level => eff.sandbox_level.wire_str(),
                        .sandbox_net => eff.sandbox_net.wire_str(),
                        .sandbox_bash => eff.sandbox_bash.wire_str(),
                    };
                    const eff_from = switch (skey) {
                        .policy_enabled => eff.policy_enabled_from,
                        .policy_default => eff.policy_default_from,
                        .sandbox => eff.sandbox_from,
                        .sandbox_level => eff.sandbox_level_from,
                        .sandbox_net => eff.sandbox_net_from,
                        .sandbox_bash => eff.sandbox_bash_from,
                    };
                    var attr_buf: [64]u8 = undefined;
                    const attr = std.mem.print(
                        &attr_buf,
                        "(effective: {s}, {s})",
                        .{ eff_word, eff_from.label() },
                    ) catch "";
                    const is_on = if (scoped) |s|
                        popup.AccessPopup.PolicySwitch.parse(s) == .on
                    else
                        false;
                    const val_fg: ?Color = if (scoped == null)
                        lines.palette.muted
                    else if (is_on)
                        lines.palette.success
                    else
                        null;
                    try put_kv_row(
                        lines,
                        margin,
                        row_state,
                        skey.label(),
                        label_w,
                        scoped orelse "inherit",
                        val_fg,
                        is_on,
                        attr,
                    );
                },
                .deny_cap => |cap| {
                    const denied = ap.policy_scopes.getPtrConst(ap.scope).deny_caps.contains(cap);
                    var mbuf: [24]u8 = undefined;
                    const meta = std.mem.print(
                        &mbuf,
                        "({s})",
                        .{popup.AccessPopup.scope_label(ap.scope)},
                    ) catch "";
                    try put_kv_row(
                        lines,
                        margin,
                        row_state,
                        cap.label(),
                        label_w,
                        if (denied) "DENIED" else "allowed",
                        if (denied) lines.palette.danger else lines.palette.muted,
                        denied,
                        meta,
                    );
                },
                .policy_add => |list| {
                    const count = ap.policy_scopes.getPtrConst(ap.scope).items_of(list).len;
                    var lbuf: [40]u8 = undefined;
                    const ltxt = std.mem.print(&lbuf, "{s} ({d})", .{ list.label(), count }) catch
                        list.label();
                    try put_kv_row(
                        lines,
                        margin,
                        row_state,
                        ltxt,
                        label_w,
                        "[Enter/a: add]",
                        lines.palette.muted,
                        false,
                        "",
                    );
                },
                .policy_item => |it| {
                    const item = ap.policy_scopes.getPtrConst(ap.scope).items_of(it.list)[it.index];
                    if (margin > 0) try lines.put_spaces(margin, .{ .bg = bg });
                    try lines.put(if (chosen) "▸ " else "  ", style, false);
                    try lines.put("  · ", dim_s, false);
                    try lines.put(item, style, false);
                    try lines.put("  [x: remove]", dim_s, false);
                    try lines.fill_row(bg);
                },
                .net_allow_add => {
                    if (popup.AccessPopup.allows_net_allow(ap.scope)) {
                        const count = ap.net_allow_scopes.getPtrConst(ap.scope).items.items.len;
                        var lbuf: [40]u8 = undefined;
                        const ltxt = std.mem.print(&lbuf, "net_allow ({d})", .{count}) catch
                            "net_allow";
                        try put_kv_row(
                            lines,
                            margin,
                            row_state,
                            ltxt,
                            label_w,
                            "[Enter/a: add]",
                            lines.palette.muted,
                            false,
                            "",
                        );
                    } else {
                        try put_kv_row(
                            lines,
                            margin,
                            row_state,
                            "net_allow",
                            label_w,
                            "Global/Project only",
                            lines.palette.muted,
                            false,
                            "",
                        );
                    }
                },
                .net_allow_item => |item_idx| {
                    const host = ap.net_allow_scopes.getPtrConst(ap.scope).items.items[item_idx];
                    if (margin > 0) try lines.put_spaces(margin, .{ .bg = bg });
                    try lines.put(if (chosen) "▸ " else "  ", style, false);
                    try lines.put("  · ", dim_s, false);
                    try lines.put(host, style, false);
                    try lines.put("  [x: remove]", dim_s, false);
                    try lines.fill_row(bg);
                },
                .account => |acct| switch (acct) {
                    .active_login => {
                        const prov = app.provider_name();
                        try put_kv_row(
                            lines,
                            margin,
                            row_state,
                            if (app.login_pending) "Cancel sign-in" else "Sign in (/login)",
                            label_w,
                            if (prov.len > 0) prov else "(no provider)",
                            if (app.login_pending) lines.palette.warning else lines.palette.accent,
                            true,
                            "[Enter]",
                        );
                    },
                    .active_logout => {
                        const prov = app.provider_name();
                        try put_kv_row(
                            lines,
                            margin,
                            row_state,
                            "Sign out (/logout)",
                            label_w,
                            if (prov.len > 0) prov else "(no provider)",
                            lines.palette.muted,
                            false,
                            "[Enter]",
                        );
                    },
                    .refresh => try put_kv_row(
                        lines,
                        margin,
                        row_state,
                        "Refresh auth",
                        label_w,
                        if (ov.providers.loaded) "re-check providers" else "load providers",
                        lines.palette.muted,
                        false,
                        "[r]",
                    ),
                    .provider => |pidx| {
                        const entry = ov.providers.entries[pidx];
                        const is_active = std.mem.eql(u8, entry.id(), app.provider_name());
                        var lbuf: [72]u8 = undefined;
                        const pname = if (is_active)
                            (std.mem.print(&lbuf, "{s} *", .{entry.name()}) catch entry.name())
                        else
                            entry.name();
                        const ok = entry.key != .none;
                        const meta: []const u8 = if (entry.sign_in)
                            (if (ok) "[Enter: sign in · x: out]" else "[Enter: sign in]")
                        else if (entry.key == .file)
                            "[Enter: key · x: rm]"
                        else
                            "[Enter: set key]";
                        try put_kv_row(
                            lines,
                            margin,
                            row_state,
                            pname,
                            label_w,
                            entry.status_label(),
                            if (ok) lines.palette.success else lines.palette.danger,
                            is_active,
                            meta,
                        );
                    },
                    .claude_info => {
                        const c = ov.providers.claude;
                        var mbuf: [160]u8 = undefined;
                        const detail: []const u8 = if (c.plan().len > 0 and c.email().len > 0)
                            (std.mem.print(&mbuf, "{s} · {s}", .{ c.plan(), c.email() }) catch "")
                        else if (c.email().len > 0)
                            c.email()
                        else
                            c.plan();
                        try put_kv_row(
                            lines,
                            margin,
                            row_state,
                            "Claude Code",
                            label_w,
                            if (c.logged_in) "signed in" else "not signed in",
                            if (c.logged_in) lines.palette.success else lines.palette.muted,
                            false,
                            detail,
                        );
                    },
                },
            }
            const row_end_y: u16 = @intCast(lines.lines.items.len);
            if (row_end_y > row_y and row_y < height) {
                app.hit_map.add(.{
                    .x = 0,
                    .y = row_y,
                    .w = lines.width,
                    .h = @min(row_end_y - row_y, height - row_y),
                }, .{ .settings_row = idx });
            }
        }
    }

    const hint = settings_hint(ov.tab, ov.editing != null, inner_w);
    try overlay_footer(lines, margin, hint, notice, spacious);
    return cursor;
}

fn layout_model_picker(lines: *Lines, app: *App, height: u16) !?Position {
    const margin = overlay_margin(lines.width);
    const picker = &app.model_picker;
    if (margin > 0) try lines.put_spaces(margin, .{});
    try lines.put("Models", lines.s_bold(), false);
    try lines.put("  /", lines.s_dim(), false);
    if (picker.filter().len > 0) {
        try lines.put(picker.filter(), lines.s_normal(), false);
    }
    const cursor = lines.position();
    try lines.newline();
    try overlay_rule(lines, margin);
    const spacious = height >= 7;
    if (spacious) try lines.newline();

    const chrome: u16 = 2 + (if (spacious) @as(u16, 2) else 0) + 1;
    const page: u16 = height -| chrome;
    app.page_rows = @max(1, page);
    const count = picker.visible_count();
    if (count == 0) {
        if (margin > 0) try lines.put_spaces(margin, .{});
        const empty_msg = if (picker.filter().len > 0) "No matching models" else "No models";
        try lines.put(empty_msg, lines.s_dim(), false);
        try lines.newline();
    } else if (page > 0) {
        popup.adjust_scroll(&picker.scroll, picker.selected, count, page);
        const first = picker.scroll;
        const current = app.status.model();
        for (first..@min(count, first + page)) |index| {
            const idx_u32: u32 = @intCast(index);
            const model = picker.visible_model(app.models, idx_u32) orelse continue;
            const row_y: u16 = @intCast(lines.lines.items.len);
            const chosen = index == picker.selected;
            const hovered = app.is_hovered(.{ .model_row = idx_u32 });
            const row_state = RowHighlight.from(chosen, hovered);
            const bg: Color = switch (row_state) {
                .selected => lines.palette.selection,
                .hovered => lines.palette.surface,
                .normal => .default,
            };
            const style: Style = switch (row_state) {
                .selected => overlay_sel_style(lines),
                .hovered => overlay_hover_style(lines),
                .normal => lines.s_normal(),
            };
            const meta_style: Style = switch (row_state) {
                .selected => overlay_sel_dim(lines),
                .hovered => overlay_hover_dim(lines),
                .normal => lines.s_dim(),
            };
            var full_buf: [256]u8 = undefined;
            const full = std.mem.print(
                &full_buf,
                "{s}/{s}",
                .{ model.provider, model.id },
            ) catch model.id;
            if (margin > 0) try lines.put_spaces(margin, .{ .bg = bg });
            try lines.put(if (chosen) "▸ " else "  ", style, false);
            try lines.put(full, style, false);
            if (std.mem.eql(u8, full, current)) {
                try lines.put(" *", .{ .fg = lines.palette.accent, .bg = bg }, false);
            }
            if (model.name.len > 0 and !std.mem.eql(u8, model.name, model.id)) {
                try lines.put("  ", meta_style, false);
                try lines.put(model.name, meta_style, false);
            }
            try lines.fill_row(bg);
            if (row_y < height) {
                app.hit_map.add(.{ .x = 0, .y = row_y, .w = lines.width, .h = 1 }, .{
                    .model_row = idx_u32,
                });
            }
        }
    }
    try overlay_footer(lines, margin, "Type to filter  Enter: select  Esc: close", "", spacious);
    return cursor;
}

fn layout_fork_picker(lines: *Lines, app: *App, height: u16) !void {
    const margin = overlay_margin(lines.width);
    const picker = &app.fork_picker;
    if (margin > 0) try lines.put_spaces(margin, .{});
    try lines.put("Fork from message", lines.s_bold(), false);
    try lines.newline();
    try overlay_rule(lines, margin);
    const spacious = height >= 7;
    if (spacious) try lines.newline();

    const chrome: u16 = 2 + (if (spacious) @as(u16, 2) else 0) + 1;
    const page: u16 = height -| chrome;
    app.page_rows = @max(1, page);
    const count: u32 = @intCast(picker.entries.items.len);
    if (count == 0) {
        if (margin > 0) try lines.put_spaces(margin, .{});
        try lines.put("No user messages", lines.s_dim(), false);
        try lines.newline();
    } else if (page > 0) {
        popup.adjust_scroll(&picker.scroll, picker.selected, count, page);
        const first = picker.scroll;
        for (first..@min(count, first + page)) |index| {
            const idx_u32: u32 = @intCast(index);
            const entry = picker.entries.items[index];
            const row_y: u16 = @intCast(lines.lines.items.len);
            const chosen = index == picker.selected;
            const hovered = app.is_hovered(.{ .fork_row = idx_u32 });
            const row_state = RowHighlight.from(chosen, hovered);
            const bg: Color = switch (row_state) {
                .selected => lines.palette.selection,
                .hovered => lines.palette.surface,
                .normal => .default,
            };
            const style: Style = switch (row_state) {
                .selected => overlay_sel_style(lines),
                .hovered => overlay_hover_style(lines),
                .normal => lines.s_normal(),
            };
            const meta_style: Style = switch (row_state) {
                .selected => overlay_sel_dim(lines),
                .hovered => overlay_hover_dim(lines),
                .normal => lines.s_dim(),
            };
            var idx_buf: [24]u8 = undefined;
            const label = std.mem.print(&idx_buf, "#{d} ", .{entry.turn_index}) catch "# ";
            if (margin > 0) try lines.put_spaces(margin, .{ .bg = bg });
            try lines.put(if (chosen) "▸ " else "  ", style, false);
            try lines.put(label, meta_style, false);
            const first_line = if (std.mem.findScalar(u8, entry.text, '\n')) |nl|
                entry.text[0..nl]
            else
                entry.text;
            try lines.put(first_line, style, false);
            try lines.fill_row(bg);
            if (row_y < height) {
                app.hit_map.add(.{ .x = 0, .y = row_y, .w = lines.width, .h = 1 }, .{
                    .fork_row = idx_u32,
                });
            }
        }
    }
    try overlay_footer(
        lines,
        margin,
        "Enter: fork before message  j/k or Up/Down: move  Esc: close",
        "",
        spacious,
    );
}

fn put_right_aligned(lines: *Lines, text: []const u8, width: u16, style: Style) !void {
    const used = lines.measure(text);
    if (used < width) {
        const pad = width - used;
        try lines.put_spaces(pad, .{ .bg = style.bg });
    }
    try lines.put(text, style, false);
}

fn layout_resume(lines: *Lines, app: *App, height: u16, now_s: i64) !?Position {
    const margin = overlay_margin(lines.width);
    const picker = &app.resume_picker;
    var cursor: ?Position = null;
    if (margin > 0) try lines.put_spaces(margin, .{});
    try lines.put("Sessions", lines.s_bold(), false);
    if (picker.mode == .browse) {
        try lines.put("  /", lines.s_dim(), false);
        if (picker.filter().len > 0) {
            try lines.put(picker.filter(), lines.s_normal(), false);
        }
        cursor = lines.position();
    } else if (picker.filter().len > 0) {
        try lines.put("  /", lines.s_dim(), false);
        try lines.put(picker.filter(), lines.s_normal(), false);
    }
    try lines.newline();
    try overlay_rule(lines, margin);
    const spacious = height >= 8;
    if (spacious) try lines.newline();

    var extra_mode_row: u16 = 0;
    switch (picker.mode) {
        .browse => {},
        .rename => {
            extra_mode_row = 1;
            if (margin > 0) try lines.put_spaces(margin, .{});
            try lines.put("Rename: ", lines.s_bold(), false);
            const rtext = picker.rename_text();
            const cut = @min(picker.rename_cursor, rtext.len);
            try lines.put(rtext[0..cut], lines.s_normal(), false);
            cursor = lines.position();
            try lines.put(rtext[cut..], lines.s_normal(), false);
            try lines.put("  (Enter: save, Esc: cancel)", lines.s_dim(), false);
            try lines.newline();
        },
        .confirm_trash => {
            extra_mode_row = 1;
            const target = if (picker.selected_entry()) |entry| entry.display_title() else "";
            if (margin > 0) try lines.put_spaces(margin, .{});
            try lines.put("Trash \"", lines.s_bold(), false);
            try lines.put(target, lines.s_bold(), false);
            try lines.put("\"? (y/n)", lines.s_bold(), false);
            try lines.newline();
        },
    }

    const notice = app.notice();
    const chrome: u16 = 2 + extra_mode_row + (if (spacious) @as(u16, 2) else 0) + 1 +
        @intFromBool(notice.len > 0);
    const page: u16 = height -| chrome;
    app.page_rows = @max(1, page);
    const count = picker.visible_count();
    if (count == 0) {
        if (margin > 0) try lines.put_spaces(margin, .{});
        const empty_msg = if (picker.filter().len > 0) "No matching sessions" else "No sessions";
        try lines.put(empty_msg, lines.s_dim(), false);
        try lines.newline();
    } else if (page > 0) {
        popup.adjust_scroll(&picker.scroll, picker.selected, count, page);
        const first = picker.scroll;
        const full_width = lines.width;
        const inner_right = full_width -| margin;
        const age_col: u16 = 10;
        const size_col: u16 = 8;
        const right_width: u16 = 3 + age_col + 3 + size_col;
        const aligned = inner_right > margin + right_width + 8;

        for (first..@min(count, first + page)) |index| {
            const idx_u32: u32 = @intCast(index);
            const entry = picker.visible_entry(idx_u32) orelse continue;
            const row_y: u16 = @intCast(lines.lines.items.len);
            const chosen = index == picker.selected;
            const hovered = app.is_hovered(.{ .resume_row = idx_u32 });
            const row_state = RowHighlight.from(chosen, hovered);
            const bg: Color = switch (row_state) {
                .selected => lines.palette.selection,
                .hovered => lines.palette.surface,
                .normal => .default,
            };
            const style: Style = switch (row_state) {
                .selected => overlay_sel_style(lines),
                .hovered => overlay_hover_style(lines),
                .normal => lines.s_normal(),
            };
            const meta_style: Style = switch (row_state) {
                .selected => overlay_sel_dim(lines),
                .hovered => overlay_hover_dim(lines),
                .normal => lines.s_dim(),
            };
            var age_buf: [16]u8 = undefined;
            var size_buf: [16]u8 = undefined;
            const age = popup.format_age(entry.last_active, now_s, &age_buf);
            const size = popup.format_size(entry.size_bytes, entry.events, &size_buf);

            if (aligned) {
                const left_width = inner_right - right_width;
                lines.width = left_width;
                if (margin > 0) try lines.put_spaces(margin, .{ .bg = bg });
                try lines.put(if (chosen) "▸ " else "  ", style, false);
                if (entry.status == .running) {
                    try lines.put("● ", style, false);
                } else if (entry.held_outside) {
                    try lines.put("lock ", meta_style, false);
                }
                try lines.put(entry.display_title(), style, false);
                if (lines.column < left_width) {
                    try lines.put_spaces(left_width - lines.column, .{ .bg = bg });
                }
                lines.width = full_width;
                try lines.put(" | ", meta_style, false);
                try put_right_aligned(lines, age, age_col, meta_style);
                try lines.put(" | ", meta_style, false);
                try put_right_aligned(lines, size, size_col, meta_style);
            } else {
                if (margin > 0) try lines.put_spaces(margin, .{ .bg = bg });
                try lines.put(if (chosen) "▸ " else "  ", style, false);
                if (entry.status == .running) {
                    try lines.put("● ", style, false);
                } else if (entry.held_outside) {
                    try lines.put("lock ", meta_style, false);
                }
                try lines.put(entry.display_title(), style, false);
                try lines.put(" | ", meta_style, false);
                try lines.put(age, meta_style, false);
                try lines.put(" | ", meta_style, false);
                try lines.put(size, meta_style, false);
            }
            try lines.fill_row(bg);
            if (row_y < height) {
                app.hit_map.add(.{ .x = 0, .y = row_y, .w = lines.width, .h = 1 }, .{
                    .resume_row = idx_u32,
                });
            }
        }
    }
    const hint: []const u8 = switch (picker.mode) {
        .browse => if (app.session_len == 0)
            "Enter: open  n: new  Ctrl+R: rename  Ctrl+D: trash  Esc: quit"
        else
            "Enter: open  Ctrl+R: rename  Ctrl+D: trash  Esc: close",
        .rename => "Enter: save  Esc: cancel",
        .confirm_trash => "y: confirm trash  n / Esc: cancel",
    };
    try overlay_footer(lines, margin, hint, notice, spacious);
    return cursor;
}
fn layout_command_popup(
    lines: *Lines,
    app: *const App,
    cmd: *popup.CommandPopup,
    max_rows: u16,
    hits: ?*hit.HitMap,
) !void {
    if (max_rows == 0) return;
    const bg = lines.palette.surface;
    const total = cmd.match_count();
    const dim_bg: Style = .{ .fg = lines.palette.muted, .bg = bg, .mods = .{ .dim = true } };
    if (total == 0) {
        const none: []const u8 = switch (cmd.listing) {
            .commands,
            .mode_values,
            .thinking_values,
            .theme_values,
            .access_values,
            => "  No matching commands",
            .files => "  No matching files",
            .symbols => "  No matching definitions",
        };
        try lines.put(none, dim_bg, false);
        try lines.fill_row(bg);
        return;
    }
    const max_items: u16 = @min(popup.CommandPopup.VISIBLE_ROWS_MAX, max_rows);
    const has_scroll = total > max_items and max_rows > 1;
    const visible: u16 = if (has_scroll)
        @min(popup.CommandPopup.VISIBLE_ROWS_MAX, max_rows - 1)
    else
        @intCast(@min(total, max_items));
    cmd.adjust_scroll(visible);
    const first = cmd.scroll;
    const last = @min(total, first + visible);

    var name_col: u16 = 12;
    for (first..last) |idx| {
        const entry = cmd.matched_entry(@intCast(idx)) orelse continue;
        const measured = lines.measure(entry.name);
        if (measured + 2 > name_col) name_col = measured + 2;
    }
    name_col = @min(name_col, @max(12, lines.width / 2));

    for (first..last) |idx| {
        const idx_u32: u32 = @intCast(idx);
        const entry = cmd.matched_entry(idx_u32) orelse continue;
        const row_y: u16 = @intCast(lines.lines.items.len);
        const chosen = idx == cmd.selected;
        const hovered = app.is_hovered(.{ .command_row = idx_u32 });
        const row_bg = if (chosen or hovered) lines.palette.selection else bg;
        const chosen_style: Style = .{
            .fg = lines.palette.strong,
            .bg = row_bg,
            .mods = .{ .bold = true, .selection = true },
        };
        const hover_style: Style = .{
            .fg = lines.palette.strong,
            .bg = row_bg,
        };
        const name_style: Style = if (chosen)
            chosen_style
        else if (hovered)
            hover_style
        else
            .{ .fg = lines.palette.text, .bg = row_bg };
        const desc_style: Style = if (chosen)
            chosen_style
        else if (hovered)
            .{ .fg = lines.palette.text, .bg = row_bg, .mods = .{ .dim = true } }
        else
            .{ .fg = lines.palette.muted, .bg = row_bg, .mods = .{ .dim = true } };
        try lines.put(if (chosen) "> " else "  ", name_style, false);
        try lines.put(entry.name, name_style, false);
        if (entry.description.len > 0 and lines.column + 2 < lines.width) {
            const target = @min(2 + name_col, lines.width -| 1);
            const pad: u16 = if (lines.column < target) target - lines.column else 2;
            try lines.put_spaces(pad, .{ .bg = row_bg });
            try lines.put(entry.description, desc_style, false);
        }
        try lines.fill_row(row_bg);
        if (hits) |hm| {
            hm.add(.{ .x = 0, .y = row_y, .w = lines.width, .h = 1 }, .{ .command_row = idx_u32 });
        }
    }
    if (has_scroll) {
        var indicator_buf: [96]u8 = undefined;
        const arrows: []const u8 = if (first > 0 and last < total)
            "↑↓"
        else if (first > 0)
            "↑"
        else
            "↓";
        const indicator = std.mem.print(
            &indicator_buf,
            "  {s} {d}-{d} of {d}  Tab: complete  Enter: run  Esc: close",
            .{ arrows, first + 1, last, total },
        ) catch "";
        try lines.put(indicator, dim_bg, false);
        try lines.fill_row(bg);
    }
}

fn layout_help(lines: *Lines, app: *App, height: u16) !void {
    app.hit_map.add(.{ .x = 0, .y = 0, .w = lines.width, .h = height }, .help_overlay_area);
    const margin = overlay_margin(lines.width);
    const spacious = height >= 7;
    const chrome: u16 = 2 + (if (spacious) @as(u16, 2) else 0) + 1;
    const page: u16 = height -| chrome;
    app.page_rows = @max(1, page);
    const total = popup.HelpOverlay.total_lines();
    const max_scroll = total -| app.page_rows;
    if (app.help_overlay.scroll > max_scroll) app.help_overlay.scroll = max_scroll;
    const first = app.help_overlay.scroll;
    const last = @min(total, first + page);

    if (margin > 0) try lines.put_spaces(margin, .{});
    try lines.put("Keymap & Commands", lines.s_bold(), false);
    if (total > page and page > 0) {
        var range_buf: [32]u8 = undefined;
        const range = std.mem.print(
            &range_buf,
            "  ({d}-{d}/{d})",
            .{ first + 1, last, total },
        ) catch "";
        try lines.put(range, lines.s_dim(), false);
    }
    try lines.newline();
    try overlay_rule(lines, margin);
    if (spacious) try lines.newline();

    if (page > 0) {
        const inner_w = lines.width -| (margin * 2);
        const key_col: u16 = @min(26, @max(12, inner_w / 2));
        var line_idx: u32 = 0;
        const groups = std.enums.values(popup.HelpOverlay.Group);
        for (groups, 0..) |group, g_idx| {
            if (g_idx > 0) {
                if (line_idx >= first and line_idx < last) try lines.newline();
                line_idx += 1;
            }
            if (line_idx >= first and line_idx < last) {
                if (margin > 0) try lines.put_spaces(margin, .{});
                try lines.put(group.title(), lines.s_bold(), false);
                try lines.newline();
            }
            line_idx += 1;
            for (popup.HelpOverlay.BINDINGS) |binding| {
                if (binding.group != group) continue;
                if (line_idx >= first and line_idx < last) {
                    if (margin > 0) try lines.put_spaces(margin, .{});
                    try lines.put("  ", lines.s_normal(), false);
                    try lines.put(binding.keys, lines.s_bold(), false);
                    if (lines.column + 2 < lines.width) {
                        const target = @min(margin + 2 + key_col, lines.width -| 1);
                        const pad: u16 = if (lines.column < target) target - lines.column else 2;
                        try lines.put_spaces(pad, .{});
                        try lines.put(binding.description, lines.s_normal(), false);
                    }
                    try lines.newline();
                }
                line_idx += 1;
            }
        }
    }
    try overlay_footer(
        lines,
        margin,
        "Up/Down/PgUp/PgDn: scroll  Esc or q: close",
        "",
        spacious,
    );
}

fn layout_subagents(lines: *Lines, app: *App, height: u16, now_ms: i64) !void {
    const margin = overlay_margin(lines.width);
    const drawer = &app.subagents;
    var title_buffer: [32]u8 = undefined;
    const title =
        std.mem.print(&title_buffer, "Subagents ({d})", .{drawer.count}) catch "Subagents";
    if (margin > 0) try lines.put_spaces(margin, .{});
    try lines.put(title, lines.s_bold(), false);
    try lines.newline();
    try overlay_rule(lines, margin);
    const spacious = height >= 7;
    if (spacious) try lines.newline();

    const notice = app.notice();
    const hint = "j/k: move  Enter: transcript  c: cancel  r: resume  Esc: close";
    if (drawer.count == 0) {
        if (margin > 0) try lines.put_spaces(margin, .{});
        try lines.put("No subagents in this session.", lines.s_dim(), false);
        try lines.newline();
        try overlay_footer(lines, margin, hint, notice, spacious);
        return;
    }

    const left_out_row: u16 = @intFromBool(drawer.left_out > 0);
    const chrome: u16 = 2 + (if (spacious) @as(u16, 2) else 0) + 1 + left_out_row +
        @intFromBool(notice.len > 0);
    const page: u16 = height -| chrome;
    app.page_rows = @max(1, page);
    if (page > 0) {
        popup.adjust_scroll(&drawer.list_scroll, drawer.choice, drawer.count, page);
        const first: u32 = @min(drawer.list_scroll, drawer.count);
        const end: u32 = @min(drawer.count, first + page);
        const usable_right = lines.width -| margin;
        var any_cost = false;
        for (drawer.list()[first..end]) |*entry| {
            if (entry.cost != null) {
                any_cost = true;
                break;
            }
        }
        const state_col_w: u16 = 9;
        const elapsed_col_w: u16 = 6;
        const cost_col_w: u16 = if (any_cost) 7 else 0;
        const right_w: u16 = state_col_w + 1 + elapsed_col_w +
            (if (cost_col_w > 0) 1 + cost_col_w else 0);
        const prefix_w: u16 = margin + 2;
        const left_budget: u16 = usable_right -| prefix_w -| right_w -| 1;
        for (drawer.list()[first..end], first..) |*entry, index| {
            const idx_u32: u32 = @intCast(index);
            const row_y: u16 = @intCast(lines.lines.items.len);
            const selected = index == drawer.choice;
            const hovered = app.is_hovered(.{ .subagents_row = idx_u32 });
            const row_state = RowHighlight.from(selected, hovered);
            const bg: Color = switch (row_state) {
                .selected => lines.palette.selection,
                .hovered => lines.palette.surface,
                .normal => .default,
            };
            const name_style: Style = switch (row_state) {
                .selected => overlay_sel_style(lines),
                .hovered => overlay_hover_style(lines),
                .normal => lines.s_normal(),
            };
            const dim_s: Style = switch (row_state) {
                .selected => overlay_sel_dim(lines),
                .hovered => overlay_hover_dim(lines),
                .normal => lines.s_dim(),
            };
            const state_text: []const u8 = if (entry.state) |st| @tagName(st) else "unknown";
            var elapsed_buffer: [24]u8 = undefined;
            const elapsed_text = subagent_elapsed(&elapsed_buffer, entry, now_ms);
            var cost_buffer: [32]u8 = undefined;
            const cost_text: []const u8 = if (entry.cost) |cost|
                (std.mem.print(&cost_buffer, "${d:.2}", .{cost}) catch "$?")
            else
                "";

            if (margin > 0) try lines.put_spaces(margin, .{ .bg = bg });
            try lines.put(
                if (selected) "▸ " else "  ",
                .{ .fg = lines.palette.accent, .bg = bg, .mods = .{ .selection = selected } },
                false,
            );
            if (left_budget > 0) {
                const show_who = left_budget >= 34 and
                    (entry.role().len > 0 or entry.model().len > 0);
                const name_cap: u16 = if (show_who) @max(12, left_budget / 2) else left_budget;
                try put_clipped(lines, entry.name(), name_style, lines.column + name_cap);
                if (show_who) {
                    const who_start = prefix_w + name_cap + 1;
                    const who_end = prefix_w + left_budget;
                    if (lines.column < who_start and who_start < who_end) {
                        try lines.put_spaces(who_start - lines.column, .{ .bg = bg });
                        if (entry.role().len > 0) {
                            try put_clipped(lines, entry.role(), dim_s, who_end);
                            if (entry.model().len > 0) {
                                try put_clipped(lines, " · ", dim_s, who_end);
                            }
                        }
                        try put_clipped(lines, entry.model(), dim_s, who_end);
                    }
                }
            }
            const right_start = usable_right -| right_w;
            if (lines.column < right_start) {
                try lines.put_spaces(right_start - lines.column, .{ .bg = bg });
            } else if (lines.column < usable_right) {
                try lines.put_spaces(1, .{ .bg = bg });
            }
            const st_style: Style = .{
                .fg = subagent_state_color(lines.palette, entry.state),
                .bg = bg,
                .mods = .{ .bold = selected, .selection = selected },
            };
            const st_end = @min(lines.column + state_col_w, usable_right);
            try put_clipped(lines, state_text, st_style, st_end);
            const el_start = right_start + state_col_w + 1;
            if (lines.column < el_start) {
                try lines.put_spaces(el_start - lines.column, .{ .bg = bg });
            } else if (lines.column < usable_right) {
                try lines.put_spaces(1, .{ .bg = bg });
            }
            try put_right_aligned(lines, elapsed_text, elapsed_col_w, dim_s);
            if (cost_col_w > 0) {
                if (lines.column < usable_right) try lines.put_spaces(1, .{ .bg = bg });
                try put_right_aligned(lines, cost_text, cost_col_w, name_style);
            }
            try lines.fill_row(bg);
            if (row_y < height) {
                app.hit_map.add(.{ .x = 0, .y = row_y, .w = lines.width, .h = 1 }, .{
                    .subagents_row = idx_u32,
                });
            }
        }
    }
    if (drawer.left_out > 0) {
        var more_buffer: [48]u8 = undefined;
        const more =
            std.mem.print(&more_buffer, "… {d} more not shown", .{drawer.left_out}) catch "";
        if (margin > 0) try lines.put_spaces(margin, .{});
        try lines.put(more, lines.s_dim(), false);
        try lines.newline();
    }
    try overlay_footer(lines, margin, hint, notice, spacious);
}
fn layout_transcript_head(lines: *Lines, app: *App) !void {
    const drawer = &app.subagents;
    assert(drawer.view == .transcript);
    assert(drawer.shown < drawer.count);
    const hovered = app.is_hovered(.subagents_transcript_back);
    const head_bg: Color = if (hovered) lines.palette.surface else .default;
    const bold_s: Style = .{
        .fg = lines.palette.strong,
        .bg = head_bg,
        .mods = .{ .bold = true },
    };
    const dim_s: Style = .{
        .fg = if (hovered) lines.palette.text else lines.palette.muted,
        .bg = head_bg,
        .mods = .{ .dim = !hovered, .underline = if (hovered) .single else .none },
    };
    try lines.put("Transcript · ", bold_s, false);
    try lines.put(drawer.list()[drawer.shown].name(), bold_s, false);
    try lines.put(" · read-only", dim_s, false);
    try lines.fill_row(head_bg);
    try lines.put("PgUp/PgDn: scroll  Esc: back", dim_s, false);
    try lines.fill_row(head_bg);
}

fn subagent_state_color(pal: theme.Palette, state: ?Subagents.State) Color {
    const known = state orelse return pal.muted;
    return switch (known) {
        .queued, .running, .sleeping => pal.warning,
        .done => pal.success,
        .failed, .died => pal.danger,
        .cancelled => pal.muted,
    };
}

/// "-" when the start is unknown; an ended run stops at its end time.
fn subagent_elapsed(buffer: *[24]u8, entry: *const Subagents.Entry, now_ms: i64) []const u8 {
    if (entry.started_ms <= 0) return "-";
    const ended = if (entry.state) |state| state.ended() else false;
    const end_ms = if (entry.ended_ms > 0) entry.ended_ms else if (ended) return "-" else now_ms;
    const text = format_duration(buffer, end_ms - entry.started_ms, 0, .completed, now_ms);
    return if (text.len == 0) "-" else text;
}

/// Spaces up to `column`; one space when the text reached it.
fn pad_to(lines: *Lines, column: u16) !void {
    const count: u16 = if (lines.column < column) column - lines.column else 1;
    try lines.put_spaces(count, .{});
}

/// Puts the graphemes of `text` that end before `end_column`.
fn put_clipped(lines: *Lines, text: []const u8, style: Style, end_column: u16) !void {
    const limit = @min(end_column, lines.width);
    var segmenter: cells.Segmenter = .{ .text = text, .method = lines.method };
    for (0..text.len) |_| {
        const grapheme = segmenter.next() orelse break;
        if (lines.column + grapheme.width > limit) break;
        try lines.put_grapheme(&grapheme, style);
    }
}

pub const UsageError = std.mem.Allocator.Error || Writer.Error;

fn layout_usage(lines: *Lines, usage: *const ProviderUsage, height: u16) UsageError!void {
    const margin = overlay_margin(lines.width);
    const spacious = height >= 7;
    var buffer: [ProviderUsage.TEXT_BYTES_MAX]u8 = undefined;
    if (margin > 0) try lines.put_spaces(margin, .{});
    try usage_line(lines, usage.title(&buffer), lines.s_bold());
    try overlay_rule(lines, margin);
    if (spacious) try lines.newline();
    if (usage.age(&buffer)) |text| {
        if (margin > 0) try lines.put_spaces(margin, .{});
        try usage_line(lines, text, lines.s_dim());
    }
    if (usage.notice(&buffer)) |text| {
        if (margin > 0) try lines.put_spaces(margin, .{});
        try usage_line(lines, text, lines.s_dim());
    }
    if (usage.website()) |url| {
        if (margin > 0) try lines.put_spaces(margin, .{});
        try usage_line(lines, url, lines.s_normal());
    }
    if (usage.snapshot) |*snapshot| {
        for (snapshot.rows()) |*row| {
            if (margin > 0) try lines.put_spaces(margin, .{});
            try usage_line(lines, ProviderUsage.row_title(row), lines.s_bold());
            if (margin > 0) try lines.put_spaces(margin, .{});
            try usage_line(lines, ProviderUsage.detail(row, &buffer), lines.s_normal());
            if (usage.pace(row)) |text| {
                if (margin > 0) try lines.put_spaces(margin, .{});
                try usage_line(lines, text, lines.s_dim());
            }
            if (usage.reset(row, &buffer)) |text| {
                if (margin > 0) try lines.put_spaces(margin, .{});
                try usage_line(lines, text, lines.s_dim());
            }
        }
    }
    try overlay_footer(lines, margin, "Esc: close", "", spacious);
}
fn usage_line(lines: *Lines, text: []const u8, style: Style) UsageError!void {
    try lines.put(text, style, true);
    try lines.newline();
}

fn clip_path_start(path: []const u8, max_cols: u16, buf: *[1024]u8) []const u8 {
    if (path.len <= max_cols or max_cols < 4) return path;
    const keep = max_cols - 1;
    var start = path.len - keep;
    // Advance to a UTF-8 boundary and prefer a '/' separator if close.
    while (start < path.len and path[start] & 0xc0 == 0x80) start += 1;
    if (std.mem.findScalar(u8, path[start..], '/')) |slash| {
        if (slash < keep / 2) start += slash;
    }
    return std.mem.print(buf, "…{s}", .{path[start..]}) catch path;
}

/// Formats session token totals (input, output, cache read, cache write) for footer line 2.
pub fn format_footer_tokens(stats: *const status_file.Status, buf: []u8) []const u8 {
    if (stats.input <= 0 and stats.output <= 0 and
        stats.cache_read <= 0 and stats.cache_write <= 0)
    {
        return "";
    }
    var in_buf: [usage_format.TEXT_MAX]u8 = undefined;
    var out_buf: [usage_format.TEXT_MAX]u8 = undefined;
    var tw: Writer = .fixed(buf);
    buf_print(&tw, "↑{s} ↓{s}", .{
        usage_format.tokens(&in_buf, @intCast(@max(0, stats.input))),
        usage_format.tokens(&out_buf, @intCast(@max(0, stats.output))),
    });
    if (stats.cache_read > 0) {
        var cache_buf: [usage_format.TEXT_MAX]u8 = undefined;
        buf_print(&tw, " R{s}", .{
            usage_format.tokens(&cache_buf, @intCast(@max(0, stats.cache_read))),
        });
    }
    if (stats.cache_write > 0) {
        var write_buf: [usage_format.TEXT_MAX]u8 = undefined;
        buf_print(&tw, " W{s}", .{
            usage_format.tokens(&write_buf, @intCast(@max(0, stats.cache_write))),
        });
    }
    return tw.buffered();
}

fn footer_two_line(lines: *Lines, app: *const App, hits: ?*hit.HitMap) !void {
    const bg = lines.palette.surface;
    const stats = &app.status;
    const full_width = lines.width;
    const margin: u16 = if (full_width > 4) 1 else 0;
    const inner_right: u16 = full_width - margin;

    // Footer Line 1: ~/path/to/cwd (branch) · title and right-aligned chips.
    var cwd_buf: [1024]u8 = undefined;
    const cwd_raw = app.cwd_display(&cwd_buf);
    const branch_text = app.branch();
    const title_text = if (app.title_len > 0) app.title() else "";
    const mode_text = app.setting_value(.mode);
    const is_full_mode = app.is_full_mode();
    const tools_all = app.tools_mode_all();
    const is_btw = app.is_btw_session();
    const sub_total = app.subagents.count;
    const sub_active = app.subagents.active_count();
    var sub_buf: [24]u8 = undefined;
    const sub_badge: []const u8 = if (sub_total > 0)
        (std.mem.print(&sub_buf, "sub:{d}", .{sub_total}) catch "")
    else
        "";

    // Measure right-hand chips so cwd + branch + title never overwrite them.
    var chips_buf: [160]u8 = undefined;
    var cw: Writer = .fixed(&chips_buf);
    if (app.login_pending) buf_write(&cw, "[login]  ");
    if (is_btw) buf_write(&cw, "[btw]  ");
    if (tools_all) buf_write(&cw, "[tools:all]  ");
    if (sub_badge.len > 0) buf_print(&cw, "{s}  ", .{sub_badge});
    buf_write(&cw, mode_text);
    if (app.busy and app.link_try == 0) buf_write(&cw, "  running");
    const chips_width = lines.measure(cw.buffered());
    const show_chips = inner_right > margin + chips_width + 4;
    const left_cap: u16 = if (show_chips) inner_right - chips_width - 2 else inner_right;
    const left_usable: u16 = left_cap -| margin;

    const branch_w: u16 = if (branch_text.len > 0) lines.measure(branch_text) + 3 else 0;
    const title_w: u16 = if (title_text.len > 0)
        @min(lines.measure(title_text) + 3, left_usable / 2)
    else
        0;
    const cwd_budget: u16 = @max(left_usable -| branch_w -| title_w, @min(left_usable, 12));
    var clipped_cwd_buf: [1024]u8 = undefined;
    const cwd_text = clip_path_start(cwd_raw, cwd_budget, &clipped_cwd_buf);

    lines.width = left_cap;
    if (margin > 0) try lines.put_spaces(margin, .{ .bg = bg });
    try lines.put(cwd_text, .{ .fg = lines.palette.strong, .bg = bg }, false);
    if (branch_text.len > 0 and lines.column + 3 < left_cap) {
        try lines.put(" (", .{ .fg = lines.palette.accent, .bg = bg }, false);
        try lines.put(branch_text, .{ .fg = lines.palette.accent, .bg = bg }, false);
        try lines.put(")", .{ .fg = lines.palette.accent, .bg = bg }, false);
    }
    if (title_text.len > 0 and lines.column + 4 < left_cap) {
        const dot_s: Style = .{ .fg = lines.palette.muted, .bg = bg, .mods = .{ .dim = true } };
        try lines.put(" · ", dot_s, false);
        try lines.put(title_text, .{ .fg = lines.palette.muted, .bg = bg }, false);
    }
    lines.width = full_width;

    const line1_y: u16 = @intCast(lines.lines.items.len);
    if (show_chips) {
        const target = inner_right - chips_width;
        if (lines.column < target) {
            try lines.put_spaces(target - lines.column, .{ .bg = bg });
        }
        if (app.login_pending) {
            const x0 = lines.column;
            const hov = app.is_hovered(.{ .footer_chip = .login });
            try lines.put("[login]", .{
                .fg = lines.palette.warning,
                .bg = if (hov) lines.palette.selection else bg,
                .mods = .{ .bold = true, .underline = if (hov) .single else .none },
            }, false);
            if (hits) |hm| {
                if (lines.column > x0) {
                    hm.add(.{ .x = x0, .y = line1_y, .w = lines.column - x0, .h = 1 }, .{
                        .footer_chip = .login,
                    });
                }
            }
            try lines.put("  ", .{ .bg = bg }, false);
        }
        if (is_btw) {
            try lines.put(
                "[btw]",
                .{ .fg = lines.palette.accent, .bg = bg, .mods = .{ .bold = true } },
                false,
            );
            try lines.put("  ", .{ .bg = bg }, false);
        }
        if (tools_all) {
            const x0 = lines.column;
            const hov = app.is_hovered(.{ .footer_chip = .tools_all });
            try lines.put("[tools:all]", .{
                .fg = lines.palette.warning,
                .bg = if (hov) lines.palette.selection else bg,
                .mods = .{ .bold = true, .underline = if (hov) .single else .none },
            }, false);
            if (hits) |hm| {
                if (lines.column > x0) {
                    hm.add(.{ .x = x0, .y = line1_y, .w = lines.column - x0, .h = 1 }, .{
                        .footer_chip = .tools_all,
                    });
                }
            }
            try lines.put("  ", .{ .bg = bg }, false);
        }
        if (sub_badge.len > 0) {
            const x0 = lines.column;
            const hov = app.is_hovered(.{ .footer_chip = .subagents });
            try lines.put(sub_badge, .{
                .fg = if (sub_active > 0)
                    lines.palette.warning
                else if (hov)
                    lines.palette.strong
                else
                    lines.palette.muted,
                .bg = if (hov) lines.palette.selection else bg,
                .mods = .{
                    .bold = sub_active > 0 or hov,
                    .underline = if (hov) .single else .none,
                },
            }, false);
            if (hits) |hm| {
                if (lines.column > x0) {
                    hm.add(.{ .x = x0, .y = line1_y, .w = lines.column - x0, .h = 1 }, .{
                        .footer_chip = .subagents,
                    });
                }
            }
            try lines.put("  ", .{ .bg = bg }, false);
        }
        {
            const x0 = lines.column;
            const hov = app.is_hovered(.{ .footer_chip = .mode });
            try lines.put(mode_text, .{
                .fg = if (is_full_mode)
                    lines.palette.warning
                else if (hov)
                    lines.palette.strong
                else
                    lines.palette.muted,
                .bg = if (hov) lines.palette.selection else bg,
                .mods = .{
                    .bold = is_full_mode or hov,
                    .underline = if (hov) .single else .none,
                },
            }, false);
            if (hits) |hm| {
                if (lines.column > x0) {
                    hm.add(.{ .x = x0, .y = line1_y, .w = lines.column - x0, .h = 1 }, .{
                        .footer_chip = .mode,
                    });
                }
            }
        }
        if (app.busy) {
            try lines.put("  ", .{ .bg = bg }, false);
            const run_s: Style = .{
                .fg = lines.palette.accent,
                .bg = bg,
                .mods = .{ .bold = true },
            };
            try lines.put("running", run_s, false);
        }
    }
    try lines.fill_row(bg);
    // Footer Line 2: tokens, cost, context %, usage meter, and (provider) model · effort.
    if (margin > 0) try lines.put_spaces(margin, .{ .bg = bg });
    const sep: []const u8 = if (full_width >= 48) "  " else " ";
    var need_sep = false;
    var tok_buf: [128]u8 = undefined;
    const tok_text = format_footer_tokens(stats, &tok_buf);
    if (tok_text.len > 0) {
        try lines.put(tok_text, .{ .fg = lines.palette.muted, .bg = bg }, false);
        need_sep = true;
    }
    var cost_buf: [usage_format.TEXT_MAX]u8 = undefined;
    const cost_text = app.format_cost(&cost_buf);
    if (need_sep) try lines.put(sep, .{ .bg = bg }, false);
    try lines.put(cost_text, .{ .fg = lines.palette.text, .bg = bg }, false);
    need_sep = true;

    if (stats.context_percent()) |pct| {
        var win_buf: [usage_format.TEXT_MAX]u8 = undefined;
        const win_text = usage_format.tokens(&win_buf, @intCast(@max(0, stats.context_window)));
        var ctx_buf: [48]u8 = undefined;
        const ctx_text = std.mem.print(&ctx_buf, "{d}%/{s}", .{ pct, win_text }) catch "";
        const ctx_fg: Color = if (pct > 90)
            lines.palette.danger
        else if (pct > 70)
            lines.palette.warning
        else
            lines.palette.muted;
        if (ctx_text.len > 0) {
            if (need_sep) try lines.put(sep, .{ .bg = bg }, false);
            try lines.put(ctx_text, .{ .fg = ctx_fg, .bg = bg }, false);
            need_sep = true;
        }
    }

    const line2_y: u16 = @intCast(lines.lines.items.len);
    if (stats.usage.snapshot) |*snapshot| {
        if (snapshot.count > 0) {
            var u_buf: [ProviderUsage.TEXT_BYTES_MAX]u8 = undefined;
            const compact = stats.usage.compact(&snapshot.rows()[0], &u_buf);
            const hov = app.is_hovered(.{ .footer_chip = .usage });
            const u_bg = if (hov) lines.palette.selection else bg;
            const u_style: Style = if (snapshot.state == .stale)
                .{
                    .fg = if (hov) lines.palette.text else lines.palette.muted,
                    .bg = u_bg,
                    .mods = .{ .dim = !hov, .underline = if (hov) .single else .none },
                }
            else
                .{
                    .fg = if (hov) lines.palette.strong else lines.palette.text,
                    .bg = u_bg,
                    .mods = .{ .underline = if (hov) .single else .none },
                };
            if (need_sep) try lines.put(sep, .{ .bg = bg }, false);
            const x0 = lines.column;
            if (compact.label.len > 0) {
                try lines.put(compact.label, u_style, false);
                try lines.put(" ", u_style, false);
            }
            try lines.put(compact.value, u_style, false);
            if (hits) |hm| {
                if (lines.column > x0) {
                    hm.add(.{ .x = x0, .y = line2_y, .w = lines.column - x0, .h = 1 }, .{
                        .footer_chip = .usage,
                    });
                }
            }
            need_sep = true;
        }
    }
    // Right-hand side: (provider) model · effort, with graceful fallbacks on narrow widths.
    var right_buf: [160]u8 = undefined;
    var rw: Writer = .fixed(&right_buf);
    const provider = app.provider_name();
    const model = stats.model_chip_name();
    const model_label = if (model.len > 0) model else "model ?";
    const effort = app.setting_value(.effort);
    if (provider.len > 0) buf_print(&rw, "({s}) ", .{provider});
    buf_write(&rw, model_label);
    buf_print(&rw, " · {s}", .{effort});
    var chosen_right: []const u8 = rw.buffered();
    var right_w = lines.measure(chosen_right);
    var short_buf: [128]u8 = undefined;
    if (lines.column + right_w + 2 > inner_right and provider.len > 0) {
        var sw: Writer = .fixed(&short_buf);
        buf_print(&sw, "{s} · {s}", .{ model_label, effort });
        chosen_right = sw.buffered();
        right_w = lines.measure(chosen_right);
    }
    if (lines.column + right_w + 2 > inner_right) {
        var ew: Writer = .fixed(&short_buf);
        buf_print(&ew, "· {s}", .{effort});
        chosen_right = ew.buffered();
        right_w = lines.measure(chosen_right);
    }
    if (lines.column + right_w + 2 <= inner_right) {
        try lines.put_spaces(inner_right - right_w - lines.column, .{ .bg = bg });
        const x0 = lines.column;
        const hov = app.is_hovered(.{ .footer_chip = .model });
        try lines.put(chosen_right, .{
            .fg = if (hov) lines.palette.strong else lines.palette.muted,
            .bg = if (hov) lines.palette.selection else bg,
            .mods = .{ .underline = if (hov) .single else .none },
        }, false);
        if (hits) |hm| {
            if (lines.column > x0) {
                hm.add(.{ .x = x0, .y = line2_y, .w = lines.column - x0, .h = 1 }, .{
                    .footer_chip = .model,
                });
            }
        }
    }
    try lines.fill_row(bg);
}
fn at(terminal: *tty.Tty, row: u16, column: u16) tty.Error!void {
    var buffer: [24]u8 = undefined;
    const sequence = std.mem.print(&buffer, "\x1b[{d};{d}H", .{ row + 1, column + 1 }) catch
        unreachable;
    try terminal.write(sequence);
}

fn spool_cached(
    screen: *Screen,
    terminal: *tty.Tty,
    chat: *const ChatCache,
    height: u16,
    tail_start: usize,
    stable_end: u32,
) tty.Error!u32 {
    // Explicit LF on the primary screen enters real scrollback on terminals which do not
    // save lines displaced by CSI S. Never spool a still-changing assistant or tool row.
    const first = tail_start -| SCROLLBACK_LINES_MAX;
    var spooled: u32 = 0;
    for (first..tail_start) |index| {
        const line = chat.lines.items[index];
        if (line.key.item >= stable_end) break;
        if (screen.exported) |key| if (!line.key.after(key)) continue;
        try at(terminal, 0, 0);
        try terminal.write("\x1b[2K");
        try terminal.write(chat.row_text(index));
        try at(terminal, height - 1, 0);
        try terminal.write("\r\n");
        screen.exported = line.key;
        spooled += 1;
    }
    return spooled;
}

/// Lays out the frame in `back`, then writes the cells that differ from `front` (all of them
/// after `clear`) and swaps the buffers: `front` holds what the terminal shows.
pub fn draw(
    screen: *Screen,
    arena: Allocator,
    terminal: *tty.Tty,
    app: *App,
    front: *cells.Buffer,
    back: *cells.Buffer,
    clear: bool,
    method: cells.WidthMethod,
    depth: diff.Depth,
    now_s: i64,
    awake_ms: i64,
) !void {
    assert(front.cols == back.cols);
    assert(front.rows == back.rows);
    if (front.cols == 0 or front.rows == 0) {
        app.hit_map.clear();
        app.hover = null;
        return;
    }
    back.clear();
    const width = front.cols;
    const height = front.rows;
    app.hit_map.reset(width, height, method);
    const pal = theme.palette(app.theme_preset);
    const chat_width: u16 = @max(1, width -| 1);
    var chat = Lines.init(arena, chat_width, method, depth, pal);
    var prompt = Lines.init(arena, width, method, depth, pal);
    var status = Lines.init(arena, width, method, depth, pal);
    var status_hits: hit.HitMap = .{};
    status_hits.reset(width, 4, method);
    const footer_margin: u16 = if (width > 4) 1 else 0;
    const workflow_available = app.workflow_text().len > 0;
    if (workflow_available) {
        const wf_hov = app.is_hovered(.footer_workflow);
        const wf_bg = if (wf_hov) pal.selection else pal.surface;
        const wf_s: Style = .{
            .fg = if (wf_hov) pal.strong else pal.muted,
            .bg = wf_bg,
            .mods = .{ .dim = !wf_hov, .underline = if (wf_hov) .single else .none },
        };
        if (footer_margin > 0) try status.put_spaces(footer_margin, .{ .bg = wf_bg });
        try status.put(app.workflow_text(), wf_s, false);
        try status.fill_row(wf_bg);
        status_hits.add(.{ .x = 0, .y = 0, .w = width, .h = 1 }, .footer_workflow);
    }
    try footer_two_line(&status, app, &status_hits);
    var prompt_spans: std.ArrayList(hit.PromptRowSpan) = .empty;
    const cursor = try layout_prompt(&prompt, &app.editor, &prompt_spans);
    const wanted_status: u16 = 2 + @as(u16, @intFromBool(workflow_available));
    const status_rows: u16 = if (height > wanted_status) wanted_status else 1;
    const text_rows = height - status_rows;
    var cmd_lines = Lines.init(arena, width, method, depth, pal);
    const overlay_open = app.has_open_overlay();
    const card = if (overlay_open) null else app.open_request();
    // An open card has the keys: the draft, then the gap and the hint of the composer, give
    // their rows to it.
    const card_rows_min: u16 = if (card) |head|
        @intCast(@min(request_rows_min(&cmd_lines, app, head), text_rows))
    else
        0;
    // The two rules, the hint and the gap.
    const composer_rows = 4;
    const prompt_rows_max: u16 = if (card == null)
        PROMPT_ROWS_MAX
    else
        @min(PROMPT_ROWS_MAX, @max(1, text_rows -| card_rows_min -| composer_rows));
    const prompt_rows: u16 = @intCast(@min(prompt.lines.items.len, prompt_rows_max, text_rows));
    const prompt_start = if (prompt_rows > 0)
        @min(cursor.y -| (prompt_rows -| 1), prompt.lines.items.len - prompt_rows)
    else
        0;
    const hint_fits = card == null or text_rows >= card_rows_min + prompt_rows + 3;
    const hint_rows: u16 = @intFromBool(text_rows > prompt_rows and hint_fits);
    const frame_rows: u16 = if (text_rows >= prompt_rows + hint_rows + 2) 2 else 0;
    const top_rule_rows: u16 = frame_rows / 2;
    var attached = Lines.init(arena, width, method, depth, pal);
    const attach_rows: u16 = if (card == null and !overlay_open) @min(
        app.attachments.count,
        ATTACH_ROWS_MAX,
        text_rows - prompt_rows - hint_rows - frame_rows,
    ) else 0;
    if (attach_rows > 0) try layout_attachments(&attached, &app.attachments, attach_rows);
    const raw_above_prompt = text_rows - prompt_rows - hint_rows - frame_rows - attach_rows;
    // Leave 1 blank breathing row above the composer top rule when room permits.
    const gap_fits = raw_above_prompt >= @max(2, card_rows_min + 1);
    const composer_gap: u16 = @intFromBool(frame_rows == 2 and gap_fits);
    const area_above_prompt = raw_above_prompt - composer_gap;
    var popup_hits: hit.HitMap = .{};
    popup_hits.reset(width, area_above_prompt, method);
    var popup_rows: u16 = 0;
    var card_cursor: ?Position = null;
    app.queue_strip_can_show = card == null and !app.command_popup.open and
        area_above_prompt > 0 and !overlay_open;
    if (card) |head| {
        if (area_above_prompt > 0) {
            card_cursor = try layout_request(
                &cmd_lines,
                app,
                head,
                &popup_hits,
                area_above_prompt,
            );
            popup_rows = @intCast(@min(cmd_lines.lines.items.len, area_above_prompt));
        }
    } else if (app.command_popup.open and area_above_prompt > 0 and !overlay_open) {
        try layout_command_popup(
            &cmd_lines,
            app,
            &app.command_popup,
            area_above_prompt,
            &popup_hits,
        );
        popup_rows = @intCast(@min(cmd_lines.lines.items.len, area_above_prompt));
    } else if (app.queue.len > 0 and area_above_prompt > 0 and !overlay_open) {
        try layout_queue(&cmd_lines, app, area_above_prompt);
        popup_rows = @intCast(@min(cmd_lines.lines.items.len, area_above_prompt));
    }
    const chat_rows = area_above_prompt - popup_rows;
    const frame_top_row = chat_rows + popup_rows + composer_gap;
    const attach_row = frame_top_row + top_rule_rows;
    const prompt_row = attach_row + attach_rows;
    const frame_bottom_row = prompt_row + prompt_rows;
    const hint_row = frame_bottom_row + top_rule_rows;
    app.page_rows = @max(1, chat_rows);

    try terminal.write(SYNC_START);
    if (screen.session_serial != app.session_serial) {
        screen.session_serial = app.session_serial;
        screen.exported = null;
    }
    var image_bytes: Writer.Allocating = .init(arena);
    try screen.images.sync_session(app.gpa, app.session_serial, front, &image_bytes.writer);
    try terminal.write(image_bytes.written());
    var overlay_cursor: ?Position = null;
    var scrolled: u32 = 0;
    if (app.status.usage.shown) {
        app.hit_map.add(.{ .x = 0, .y = 0, .w = width, .h = text_rows }, .usage_overlay_area);
        chat.width = width;
        try layout_usage(&chat, &app.status.usage, text_rows);
        paint_lines(back, &chat, 0, @min(chat.lines.items.len, text_rows), 0);
    } else if (app.help_overlay.open) {
        chat.width = width;
        try layout_help(&chat, app, text_rows);
        paint_lines(back, &chat, 0, @min(chat.lines.items.len, text_rows), 0);
    } else if (app.subagents.open) {
        chat.width = width;
        switch (app.subagents.view) {
            .list => {
                try layout_subagents(&chat, app, text_rows, now_s * 1000);
                paint_lines(back, &chat, 0, @min(chat.lines.items.len, text_rows), 0);
            },
            .transcript => {
                var head = Lines.init(arena, width, method, depth, pal);
                try layout_transcript_head(&head, app);
                const head_rows: u16 = @intCast(@min(head.lines.items.len, text_rows));
                paint_lines(back, &head, 0, head_rows, 0);
                if (head_rows > 0) {
                    app.hit_map.add(.{
                        .x = 0,
                        .y = 0,
                        .w = width,
                        .h = head_rows,
                    }, .subagents_transcript_back);
                }
                const body_rows = text_rows - head_rows;
                if (body_rows > 0) {
                    app.hit_map.add(.{
                        .x = 0,
                        .y = head_rows,
                        .w = width,
                        .h = body_rows,
                    }, .subagents_transcript_area);
                }
                app.page_rows = @max(1, body_rows);
                const drawer = &app.subagents;
                const wanted: u32 = @as(u32, body_rows) +| @as(u32, drawer.scroll) +|
                    VIEW_MARGIN_LINES;
                chat.width = chat_width;
                _ = try layout_chat(screen, &chat, app, now_s, wanted, .off);
                const count = chat.lines.items.len;
                drawer.scroll = @intCast(@min(drawer.scroll, count -| body_rows));
                const end = count - drawer.scroll;
                paint_lines(back, &chat, end -| body_rows, end, head_rows);
            },
        }
    } else if (app.resume_picker.open) {
        chat.width = width;
        overlay_cursor = try layout_resume(&chat, app, text_rows, now_s);
        paint_lines(back, &chat, 0, @min(chat.lines.items.len, text_rows), 0);
    } else if (app.model_picker.open) {
        chat.width = width;
        overlay_cursor = try layout_model_picker(&chat, app, text_rows);
        paint_lines(back, &chat, 0, @min(chat.lines.items.len, text_rows), 0);
    } else if (app.fork_picker.open) {
        chat.width = width;
        try layout_fork_picker(&chat, app, text_rows);
        paint_lines(back, &chat, 0, @min(chat.lines.items.len, text_rows), 0);
    } else if (app.settings_overlay.open) {
        chat.width = width;
        overlay_cursor = try layout_settings_overlay(&chat, app, text_rows);
        paint_lines(back, &chat, 0, @min(chat.lines.items.len, text_rows), 0);
    } else {
        const allow_spool_layout = popup_rows == 0 and app.page_offset == 0;
        const spool_from: Spool = if (!allow_spool_layout)
            .off
        else if (screen.exported) |key|
            .{ .after = key }
        else
            .all;
        const wanted: u32 = @as(u32, chat_rows) +| @as(u32, @intCast(app.page_offset)) +|
            VIEW_MARGIN_LINES;
        const notice_text = app.notice();
        const source = app.chat_timeline();
        const sub_key = subagent_cache_key(app);
        const chat_key: ChatCacheKey = .{
            .source_ptr = @intFromPtr(source),
            .timeline_revision = source.revision,
            .session_serial = app.session_serial,
            .width = chat.width,
            .method = method,
            .depth = depth,
            .theme_preset = app.theme_preset,
            .tools_expanded = app.tools_expanded,
            .script_wrap = app.script_wrap,
            .scripts_full = app.scripts_full,
            .thinking_shown = app.thinking_shown,
            .subagent_session_hash = sub_key.hash,
            .subagent_session_len = sub_key.len,
            .image_look = screen.images.look(),
            .loading_session = app.loading_session(),
            .turn_running = source.turn_status == .running,
            .notice_hash = std.hash.Wyhash.hash(0, notice_text),
            .notice_len = notice_text.len,
            .request_hash = if (app.open_request()) |head| std.hash.Wyhash.hash(0, head.id) else 0,
        };
        if (screen.chat_cache.matches(chat_key, now_s, wanted, spool_from)) {
            screen.chat_cache.hits += 1;
        } else {
            screen.chat_cache.misses += 1;
            const meta = try layout_chat(screen, &chat, app, now_s, wanted, spool_from);
            try screen.chat_cache.capture(
                app.gpa,
                &chat,
                chat_key,
                now_s,
                meta,
                wanted,
                spool_from,
            );
        }
        const count = screen.chat_cache.lines.items.len;
        if (allow_spool_layout and !clear) {
            const tail_start = count -| area_above_prompt;
            const spooled = try screen.spool_cached(
                terminal,
                &screen.chat_cache,
                height,
                tail_start,
                screen.chat_cache.stable_end,
            );
            // Each spooled line scrolled the terminal up by one row.
            front.scroll_up(spooled);
            scrolled = spooled;
        }
        const tail_start = count -| chat_rows;
        app.page_offset = @intCast(@min(app.page_offset, tail_start));
        const end = count - app.page_offset;
        const visible_first = end -| chat_rows;
        paint_cached_lines(back, &screen.chat_cache, visible_first, end, 0);
        if (chat_rows > 0) {
            app.hit_map.add(.{ .x = 0, .y = 0, .w = width, .h = chat_rows }, .chat_area);
            const row_count = source.row_count();
            for (visible_first..end, 0..) |cache_idx, offset| {
                const screen_y: u16 = @intCast(offset);
                if (screen_y >= chat_rows) break;
                const item_idx = screen.chat_cache.lines.items[cache_idx].key.item;
                if (item_idx >= row_count) continue;
                switch (source.row(item_idx).kind) {
                    .tool_call => app.hit_map.add(
                        .{ .x = 0, .y = screen_y, .w = width, .h = 1 },
                        .chat_tool_toggle,
                    ),
                    .reasoning => app.hit_map.add(
                        .{ .x = 0, .y = screen_y, .w = width, .h = 1 },
                        .chat_reasoning_toggle,
                    ),
                    else => {},
                }
            }
        }
        if (popup_rows > 0) {
            paint_lines(back, &cmd_lines, 0, popup_rows, chat_rows);
            app.hit_map.append_shifted(&popup_hits, chat_rows, popup_rows);
        }
        if (frame_rows == 2) {
            const focused = !app.command_popup.open and card == null and !app.queue_selected();
            const overflow = prompt.lines.items.len -| prompt_rows;
            var top_rule = Lines.init(arena, width, method, depth, pal);
            const running: ?Running = if (app.turn_started_ms) |started_ms|
                .{ .started_ms = started_ms, .now_ms = awake_ms, .retry = app.retry }
            else
                null;
            try layout_editor_rule(
                &top_rule,
                focused,
                running,
                app.queue_edit_mode(),
                app.link_try,
                overflow,
                app.page_offset,
            );
            paint_lines(back, &top_rule, 0, 1, frame_top_row);
            var bottom_rule = Lines.init(arena, width, method, depth, pal);
            try layout_editor_rule(&bottom_rule, focused, null, null, 0, 0, 0);
            paint_lines(back, &bottom_rule, 0, 1, frame_bottom_row);
        }
        if (attach_rows > 0) paint_lines(back, &attached, 0, attach_rows, attach_row);
        if (prompt_rows > 0) {
            paint_lines(back, &prompt, prompt_start, prompt_start + prompt_rows, prompt_row);
            app.hit_map.add(
                .{ .x = 0, .y = prompt_row, .w = width, .h = prompt_rows },
                .composer_area,
            );
            const span_end = @min(prompt_start + prompt_rows, prompt_spans.items.len);
            if (prompt_start < span_end) {
                for (prompt_spans.items[prompt_start..span_end], 0..) |span, offset| {
                    var mapped = span;
                    mapped.screen_row = prompt_row + @as(u16, @intCast(offset));
                    app.hit_map.add_prompt_row(mapped);
                }
            }
        }
        if (hint_rows > 0) {
            var hint = Lines.init(arena, width, method, depth, pal);
            const hint_margin: u16 = if (width > 4) 1 else 0;
            const hint_usable = if (width >= 80)
                width -| hint_margin
            else
                width -| (hint_margin * 2);
            if (hint_margin > 0) try hint.put_spaces(hint_margin, .{});
            try hint.put(hint_line_for_width(hint_usable), hint.s_dim(), false);
            try hint.newline();
            paint_lines(back, &hint, 0, 1, hint_row);
        }
    }
    paint_lines(back, &status, 0, status_rows, text_rows);
    app.hit_map.append_shifted(&status_hits, text_rows, status_rows);
    if (app.hover) |active_hover| {
        if (!app.hit_map.contains_kind(active_hover)) app.hover = null;
    }
    if (clear) front.clear();
    const image_update = try screen.images.present(
        app.gpa,
        arena,
        app.chat_timeline(),
        front,
        back,
        .{ .clear = clear, .scrolled = scrolled },
    );
    try terminal.write(image_update.before);
    var out: Writer.Allocating = .init(arena);
    _ = try diff.diff(front, back, &out.writer, .{
        .depth = depth,
        .method = method,
        .clear = clear,
        .sync = false,
    });
    try terminal.write(out.written());
    try terminal.write(image_update.after);
    std.mem.swap(cells.Buffer, front, back);
    const show_cursor = !overlay_open and card == null and
        !app.queue_selected() and prompt_rows > 0;
    if (overlay_cursor) |position| {
        if (position.y < text_rows) {
            try at(terminal, @intCast(position.y), @min(position.x, width -| 1));
            try terminal.write("\x1b[?25h");
        }
    } else if (card_cursor) |position| {
        if (position.y < popup_rows) {
            try at(terminal, @intCast(chat_rows + position.y), @min(position.x, width -| 1));
            try terminal.write("\x1b[?25h");
        }
    } else if (show_cursor) {
        const cy = prompt_row + cursor.y - prompt_start;
        if (cy < height) {
            try at(terminal, @intCast(cy), @min(cursor.x, width -| 1));
            try terminal.write("\x1b[?25h");
        }
    }
    try terminal.write(SYNC_END);
    try terminal.flush();
}

/// Puts the lines `first` to `end` in `back` from `row` down; rows past the screen clip.
pub fn paint_lines(
    back: *cells.Buffer,
    lines: *const Lines,
    first: usize,
    end: usize,
    row: u16,
) void {
    const back_cells = back.cells.slice();
    const texts = back_cells.items(.text);
    const widths = back_cells.items(.width);
    const styles = back_cells.items(.style);
    const cols = back.cols;
    const rows = back.rows;
    const full_clip = back.clip.left == 0 and back.clip.top == 0 and
        back.clip.right == cols and back.clip.bottom == rows;
    for (first..end, 0..) |index, offset| {
        const y_u32 = @as(u32, row) + @as(u32, @intCast(offset));
        if (y_u32 >= rows) break;
        const y: i32 = @intCast(y_u32);
        const row_base = y_u32 * cols;
        const cells_first = if (index > 0) lines.lines.items[index - 1].cells_end else 0;
        const line_cells = lines.cells.items[cells_first..lines.lines.items[index].cells_end];
        for (line_cells) |cell| {
            var style = cell.style;
            if (cell.link.len > 0) style.link = back.add_link(cell.link);
            if (full_clip and cell.x < cols and cell.width == 1 and
                (cell.codepoint != 0 or cell.text_len == 0))
            {
                const pos = row_base + cell.x;
                if (widths[pos] == 1) {
                    texts[pos] = if (cell.codepoint != 0) .codepoint(cell.codepoint) else .blank;
                    styles[pos] = style;
                    continue;
                }
            }
            if (cell.codepoint != 0) {
                back.put(cell.x, y, .codepoint(cell.codepoint), cell.width, style);
                continue;
            }
            if (cell.text_len == 0) {
                back.put(cell.x, y, .blank, 1, style);
                continue;
            }
            const bytes = lines.cell_text.items[cell.text_start..][0..cell.text_len];
            var segmenter: cells.Segmenter = .{ .text = bytes, .method = lines.method };
            const grapheme = segmenter.next() orelse continue;
            back.put_grapheme(cell.x, y, &grapheme, style);
        }
    }
}

/// Puts cached chat lines `first` to `end` in `back` from `row` down without rebuilding `Lines`.
fn paint_cached_lines(
    back: *cells.Buffer,
    chat: *const ChatCache,
    first: usize,
    end: usize,
    row: u16,
) void {
    const back_cells = back.cells.slice();
    const texts = back_cells.items(.text);
    const widths = back_cells.items(.width);
    const styles = back_cells.items(.style);
    const cols = back.cols;
    const rows = back.rows;
    const full_clip = back.clip.left == 0 and back.clip.top == 0 and
        back.clip.right == cols and back.clip.bottom == rows;
    for (first..end, 0..) |index, offset| {
        const y_u32 = @as(u32, row) + @as(u32, @intCast(offset));
        if (y_u32 >= rows) break;
        const y: i32 = @intCast(y_u32);
        const row_base = y_u32 * cols;
        const cells_first = if (index > 0) chat.lines.items[index - 1].cells_end else 0;
        const line_cells = chat.cells.items[cells_first..chat.lines.items[index].cells_end];
        for (line_cells) |cell| {
            var style = cell.style;
            if (cell.link_len > 0) {
                const link = chat.link_bytes.items[cell.link_start..][0..cell.link_len];
                style.link = back.add_link(link);
            }
            if (full_clip and cell.x < cols and cell.width == 1 and
                (cell.codepoint != 0 or cell.text_len == 0))
            {
                const pos = row_base + cell.x;
                if (widths[pos] == 1) {
                    texts[pos] = if (cell.codepoint != 0) .codepoint(cell.codepoint) else .blank;
                    styles[pos] = style;
                    continue;
                }
            }
            if (cell.codepoint != 0) {
                back.put(cell.x, y, .codepoint(cell.codepoint), cell.width, style);
                continue;
            }
            if (cell.text_len == 0) {
                back.put(cell.x, y, .blank, 1, style);
                continue;
            }
            const bytes = chat.cell_text.items[cell.text_start..][0..cell.text_len];
            var segmenter: cells.Segmenter = .{ .text = bytes, .method = chat.method };
            const grapheme = segmenter.next() orelse continue;
            back.put_grapheme(cell.x, y, &grapheme, style);
        }
    }
}
pub fn finish(terminal: *tty.Tty, height: u16) tty.Error!void {
    try at(terminal, height -| 1, 0);
    try terminal.write("\r\n");
    try terminal.flush();
}

test "tui screen: row render cache hits on unchanged lines and invalidates on context change" {
    const testing = std.testing;
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var app = App.init(gpa, .{ .root = "/proj", .cwd = "/proj" }, "/proj", "/home/u");
    defer app.deinit();
    try app.timeline.load(arena, .{
        .snapshot_seq = 2,
        .session = .{ .id = "s_cache", .title = "Cache", .status = .idle, .last_seq = 2 },
        .items = &.{
            .{
                .id = "u1",
                .kind = .user_message,
                .status = .completed,
                .data = .{ .object = blk: {
                    var obj: std.json.ObjectMap = .empty;
                    try obj.put(arena, "text", .{
                        .string = "Summarize **changes** in `screen.zig`",
                    });
                    break :blk obj;
                } },
            },
            .{
                .id = "a1",
                .kind = .agent_message,
                .status = .completed,
                .data = .{ .object = blk: {
                    var obj: std.json.ObjectMap = .empty;
                    try obj.put(arena, "text", .{
                        .string = "Done with [link](https://example.com).",
                    });
                    break :blk obj;
                } },
            },
        },
    });

    var screen: Screen = .{};
    defer screen.deinit(gpa);
    const pal = theme.palette(app.theme_preset);

    // Frame 1: measure pass populates cache, emit pass hits it immediately.
    var first_lines = Lines.init(arena, 79, .grapheme_cluster, .truecolor, pal);
    _ = try layout_chat(&screen, &first_lines, &app, 100, 20, .off);
    try testing.expect(screen.row_cache.hits >= 2);
    try testing.expectEqual(@as(u64, 0), screen.row_cache.invalidations);
    const first_bytes = try arena.dupe(u8, first_lines.output.writer.buffered());

    // Frame 2 (unchanged viewport): hits cache again with identical rendered bytes.
    const hits_after_first = screen.row_cache.hits;
    var second_lines = Lines.init(arena, 79, .grapheme_cluster, .truecolor, pal);
    _ = try layout_chat(&screen, &second_lines, &app, 101, 20, .off);
    try testing.expect(screen.row_cache.hits > hits_after_first);
    try testing.expectEqual(@as(u64, 0), screen.row_cache.invalidations);
    try testing.expectEqualStrings(first_bytes, second_lines.output.writer.buffered());

    // Width change invalidates cache cleanly.
    var narrow_lines = Lines.init(arena, 40, .grapheme_cluster, .truecolor, pal);
    _ = try layout_chat(&screen, &narrow_lines, &app, 102, 20, .off);
    try testing.expectEqual(@as(u64, 1), screen.row_cache.invalidations);

    // tools_expanded toggle invalidates cache cleanly.
    app.tools_expanded = true;
    var expanded_lines = Lines.init(arena, 40, .grapheme_cluster, .truecolor, pal);
    _ = try layout_chat(&screen, &expanded_lines, &app, 103, 20, .off);
    try testing.expectEqual(@as(u64, 2), screen.row_cache.invalidations);
}

test "tui screen: format_footer_tokens formats input, output, cache read and cache write" {
    const testing = std.testing;
    var buf: [128]u8 = undefined;
    var st: status_file.Status = .{};
    try testing.expectEqualStrings("", format_footer_tokens(&st, &buf));

    st.input = 12_500;
    st.output = 1_400;
    st.cache_read = 8_000;
    try testing.expectEqualStrings("↑12.5K ↓1.4K R8.0K", format_footer_tokens(&st, &buf));

    st.cache_write = 3_200;
    try testing.expectEqualStrings("↑12.5K ↓1.4K R8.0K W3.2K", format_footer_tokens(&st, &buf));

    st = .{ .cache_write = 500 };
    try testing.expectEqualStrings("↑0 ↓0 W500", format_footer_tokens(&st, &buf));
}

test "tui screen: benchmark 120-turn timeline typing, streaming, and spinner" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const testing = std.testing;
    const gpa = testing.allocator;
    var setup_arena: std.heap.ArenaAllocator = .init(gpa);
    defer setup_arena.deinit();
    const sa = setup_arena.allocator();

    var app = App.init(gpa, .{ .root = "/proj", .cwd = "/proj" }, "/proj", "/home/u");
    defer app.deinit();

    const turns: u32 = 120;
    var items: std.ArrayList(wire.Item) = .empty;
    for (0..turns) |t| {
        const u_id = try std.fmt.allocPrint(sa, "u{d}", .{t});
        const r_id = try std.fmt.allocPrint(sa, "r{d}", .{t});
        const c_id = try std.fmt.allocPrint(sa, "c{d}", .{t});
        const ch_id = try std.fmt.allocPrint(sa, "ch{d}", .{t});
        const a_id = try std.fmt.allocPrint(sa, "a{d}", .{t});

        var u_obj: std.json.ObjectMap = .empty;
        try u_obj.put(sa, "text", .{ .string = "Inspect ui/tui/screen.zig and optimize frames." });
        try items.append(sa, .{
            .id = u_id,
            .kind = .user_message,
            .status = .completed,
            .data = .{ .object = u_obj },
        });

        var r_obj: std.json.ObjectMap = .empty;
        try r_obj.put(sa, "text", .{
            .string = "Check layout_chat and row caching.\nVerify streaming deltas.",
        });
        try items.append(sa, .{
            .id = r_id,
            .kind = .reasoning,
            .status = .completed,
            .data = .{ .object = r_obj },
        });

        var c_args: std.json.ObjectMap = .empty;
        try c_args.put(sa, "code", .{
            .string = "local r = read{path=\"ui/tui/screen.zig\", lines={1, 80}}\ntext(r.text)",
        });
        var c_obj: std.json.ObjectMap = .empty;
        try c_obj.put(sa, "tool", .{ .string = "codemode" });
        try c_obj.put(sa, "args", .{ .object = c_args });
        try c_obj.put(sa, "output", .{ .string = "read 80 lines from ui/tui/screen.zig" });
        try items.append(sa, .{
            .id = c_id,
            .kind = .tool_call,
            .status = .completed,
            .data = .{ .object = c_obj },
        });

        var ch_args: std.json.ObjectMap = .empty;
        try ch_args.put(sa, "path", .{ .string = "ui/tui/screen.zig" });
        var ch_obj: std.json.ObjectMap = .empty;
        try ch_obj.put(sa, "tool", .{ .string = "read" });
        try ch_obj.put(sa, "parent", .{ .string = c_id });
        try ch_obj.put(sa, "args", .{ .object = ch_args });
        try items.append(sa, .{
            .id = ch_id,
            .kind = .tool_call,
            .status = .completed,
            .data = .{ .object = ch_obj },
        });

        var a_obj: std.json.ObjectMap = .empty;
        try a_obj.put(sa, "text", .{
            .string = "Updated `layout_chat` and `RowCache`:\n\n```zig\n" ++
                "pub fn render(screen: *Screen, width: u16) !void {\n" ++
                "    for (0..width) |col| _ = col;\n" ++
                "}\n```\n\nAll **checks** pass on `ui/tui/screen.zig`.",
        });
        try items.append(sa, .{
            .id = a_id,
            .kind = .agent_message,
            .status = .completed,
            .data = .{ .object = a_obj },
        });
    }
    try app.timeline.load(sa, .{
        .snapshot_seq = turns * 5,
        .session = .{
            .id = "s_bench",
            .title = "Bench",
            .status = .idle,
            .last_seq = turns * 5,
        },
        .items = items.items,
    });

    const devnull = try std.Io.Dir.cwd().openFile(
        testing.io,
        "/dev/null",
        .{ .mode = .write_only },
    );
    defer devnull.close(testing.io);
    var terminal: tty.Tty = .{ .fd = devnull.handle };
    var front = try cells.Buffer.init(gpa, 120, 40);
    defer front.deinit(gpa);
    var back = try cells.Buffer.init(gpa, 120, 40);
    defer back.deinit(gpa);

    var screen: Screen = .{};
    defer screen.deinit(gpa);
    var frame_arena: std.heap.ArenaAllocator = .init(gpa);
    defer frame_arena.deinit();

    // 1. Cold frame
    const t0 = std.Io.Timestamp.now(testing.io, .awake);
    try screen.draw(
        frame_arena.allocator(),
        &terminal,
        &app,
        &front,
        &back,
        true,
        .grapheme_cluster,
        .truecolor,
        1000,
        1000_000,
    );
    const t1 = std.Io.Timestamp.now(testing.io, .awake);
    _ = frame_arena.reset(.retain_capacity);

    // 2. Typing 50 keystrokes in idle 120-turn session
    const type_start = std.Io.Timestamp.now(testing.io, .awake);
    for (0..50) |i| {
        const ch: u8 = @intCast('a' + (i % 26));
        _ = app.editor.insert(&.{ch}, .typed);
        const awake_ms: i64 = 1000_000 + @as(i64, @intCast(i * 20));
        try screen.draw(
            frame_arena.allocator(),
            &terminal,
            &app,
            &front,
            &back,
            false,
            .grapheme_cluster,
            .truecolor,
            1000,
            awake_ms,
        );
        _ = frame_arena.reset(.retain_capacity);
    }
    const type_end = std.Io.Timestamp.now(testing.io, .awake);

    // 3. Streaming 100 deltas into a live assistant message with code fence (~6 KB total)
    app.busy = true;
    app.turn_started_ms = 2000_000;
    var live_start_obj: std.json.ObjectMap = .empty;
    try live_start_obj.put(sa, "text", .{ .string = "" });
    const start_item_json = try std.json.Stringify.valueAlloc(sa, wire.Item{
        .id = "a_live",
        .kind = .agent_message,
        .status = .running,
        .data = .{ .object = live_start_obj },
    }, .{});
    const start_val = try std.json.parseFromSliceLeaky(std.json.Value, sa, start_item_json, .{});
    _ = try app.timeline.apply(sa, .{
        .session = "s_bench",
        .seq = turns * 5 + 1,
        .type = .@"item.started",
        .data = start_val,
    });
    const chunk = "Streaming line with `code` and **bold** text across cells.\n";
    var offset: i64 = 0;
    const stream_start = std.Io.Timestamp.now(testing.io, .awake);
    for (0..100) |i| {
        const d_json = try std.json.Stringify.valueAlloc(sa, wire.ItemDeltaData{
            .item = "a_live",
            .field = "text",
            .offset = offset,
            .text = chunk,
        }, .{});
        const d_val = try std.json.parseFromSliceLeaky(std.json.Value, sa, d_json, .{});
        _ = try app.timeline.apply(sa, .{
            .session = "s_bench",
            .seq = turns * 5 + 2 + @as(i64, @intCast(i)),
            .type = .@"item.delta",
            .data = d_val,
        });
        offset += @intCast(chunk.len);
        const awake_ms: i64 = 2000_000 + @as(i64, @intCast(i * 16));
        try screen.draw(
            frame_arena.allocator(),
            &terminal,
            &app,
            &front,
            &back,
            false,
            .grapheme_cluster,
            .truecolor,
            1001,
            awake_ms,
        );
        _ = frame_arena.reset(.retain_capacity);
    }
    const stream_end = std.Io.Timestamp.now(testing.io, .awake);

    // 4. 50 spinner ticks (100ms each) while live message sits open with no new deltas
    const spin_start = std.Io.Timestamp.now(testing.io, .awake);
    for (0..50) |i| {
        const now_s: i64 = 1002 + @as(i64, @intCast(i / 10));
        const awake_ms: i64 = 2002_000 + @as(i64, @intCast(i * 100));
        try screen.draw(
            frame_arena.allocator(),
            &terminal,
            &app,
            &front,
            &back,
            false,
            .grapheme_cluster,
            .truecolor,
            now_s,
            awake_ms,
        );
        _ = frame_arena.reset(.retain_capacity);
    }
    const spin_end = std.Io.Timestamp.now(testing.io, .awake);
    try testing.expect(t1.nanoseconds >= t0.nanoseconds);
    try testing.expect(type_end.nanoseconds >= type_start.nanoseconds);
    try testing.expect(stream_end.nanoseconds >= stream_start.nanoseconds);
    try testing.expect(spin_end.nanoseconds >= spin_start.nanoseconds);
    // 50 typing frames + 50 spinner frames must hit the whole-chat layout cache 100%.
    try testing.expectEqual(@as(u64, 100), screen.chat_cache.hits);
    try testing.expectEqual(@as(u64, 101), screen.chat_cache.misses);
    // Unchanged completed rows hit the O(1) row cache across cold + streaming frames.
    try testing.expect(screen.row_cache.hits >= 300);
}

test "tui screen: footer line 2 preserves thinking effort on narrow 80-col widths" {
    const testing = std.testing;
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var app = App.init(gpa, .{ .root = "/proj", .cwd = "/proj" }, "/proj", "/home/u");
    defer app.deinit();
    app.status.set_setting(.{
        .key = "model",
        .value = .{ .string = "claude-subscription/claude-opus-4-6" },
        .scope = .session,
    });
    app.status.set_setting(.{
        .key = "thinking",
        .value = .{ .string = "high" },
        .scope = .session,
    });
    app.status.input = 42_500;
    app.status.output = 12_400;
    app.status.cache_read = 180_000;
    app.status.cache_write = 12_000;
    app.status.context_tokens = 420_000;
    app.status.context_window = 1_000_000;
    app.raw_cost = 1.25;

    const pal = theme.palette(app.theme_preset);
    var status = Lines.init(arena, 80, .grapheme_cluster, .truecolor, pal);
    try footer_two_line(&status, &app, null);
    try testing.expectEqual(@as(usize, 2), status.lines.items.len);
    const line2 = status.row_text(1);
    try testing.expect(std.mem.find(u8, line2, "high") != null);
}

test "tui screen: live and redacted reasoning rows render without dropping empty text" {
    const testing = std.testing;
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var app = App.init(gpa, .{ .root = "/proj", .cwd = "/proj" }, "/proj", "/home/u");
    defer app.deinit();
    try app.timeline.load(arena, .{
        .snapshot_seq = 3,
        .session = .{ .id = "s_think", .title = "Think", .status = .running, .last_seq = 3 },
        .items = &.{
            .{
                .id = "r_redacted",
                .kind = .reasoning,
                .status = .completed,
                .at = "2026-01-01T00:00:00Z",
                .data = .{ .object = blk: {
                    var obj: std.json.ObjectMap = .empty;
                    try obj.put(arena, "text", .{ .string = "" });
                    break :blk obj;
                } },
            },
            .{
                .id = "a1",
                .kind = .agent_message,
                .status = .completed,
                .at = "2026-01-01T00:00:06Z",
                .data = .{ .object = blk: {
                    var obj: std.json.ObjectMap = .empty;
                    try obj.put(arena, "text", .{ .string = "Answer." });
                    break :blk obj;
                } },
            },
            .{
                .id = "r_live",
                .kind = .reasoning,
                .status = .running,
                .at = "2026-01-01T00:00:10Z",
                .data = .{ .object = blk: {
                    var obj: std.json.ObjectMap = .empty;
                    try obj.put(arena, "text", .{ .string = "" });
                    break :blk obj;
                } },
            },
        },
    });

    var screen: Screen = .{};
    defer screen.deinit(gpa);
    const pal = theme.palette(app.theme_preset);
    var lines = Lines.init(arena, 79, .grapheme_cluster, .truecolor, pal);
    const live_now_s = client_file.time.epoch_seconds("2026-01-01T00:00:13Z").?;
    const meta = try layout_chat(&screen, &lines, &app, live_now_s, 20, .off);
    try testing.expect(meta.has_live_timer);
    const out = lines.output.writer.buffered();
    try testing.expect(std.mem.find(u8, out, "▸ Thinking (6s)") != null);
    try testing.expect(std.mem.find(u8, out, "Thinking (3s)") != null);
}

test "tui screen: SettingsOverlay tabs, edit cursor, Account login pending, and 60-col safety" {
    const testing = std.testing;
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var app = App.init(gpa, .{ .root = "/proj", .cwd = "/proj" }, "/proj", "/home/u");
    defer app.deinit();
    const pal = theme.palette(app.theme_preset);

    // 1. Policy tab normal mode: tab bar, status banner, rule, Scope, adaptive hint.
    app.settings_overlay.show(.policy);
    var normal = Lines.init(arena, 80, .grapheme_cluster, .truecolor, pal);
    const norm_cursor = try layout_settings_overlay(&normal, &app, 16);
    try testing.expectEqual(@as(?Position, null), norm_cursor);
    try testing.expect(normal.lines.items.len >= 6);
    const norm_all = try test_strip_ansi(arena, normal.output.writer.buffered());
    try testing.expect(std.mem.find(u8, norm_all, "1 General") != null);
    try testing.expect(std.mem.find(u8, norm_all, "[3 Policy]") != null);
    try testing.expect(std.mem.find(u8, norm_all, "Policy OFF") != null);
    try testing.expect(std.mem.find(u8, norm_all, "─") != null);
    try testing.expect(std.mem.find(u8, norm_all, "Scope") != null);
    try testing.expect(std.mem.find(u8, norm_all, "Tab switch") != null);

    // 2. Policy tab edit mode: exposes cursor position on edit prompt and shows edit hint.
    app.settings_overlay.editing = .{ .policy_rule = .allow_dirs };
    @memcpy(app.settings_overlay.input_bytes[0..3], "src");
    app.settings_overlay.input_len = 3;
    app.settings_overlay.input_cursor = 3;
    var editing = Lines.init(arena, 80, .grapheme_cluster, .truecolor, pal);
    const edit_cursor = try layout_settings_overlay(&editing, &app, 16);
    try testing.expect(edit_cursor != null);
    const edit_all = try test_strip_ansi(arena, editing.output.writer.buffered());
    try testing.expect(std.mem.find(u8, edit_all, "Add to allow_dirs (Session): src") != null);
    try testing.expect(std.mem.find(u8, edit_all, "Enter save · Esc cancel") != null);

    // 3. Account tab with pending login displays inline URL & status cleanly at 60 cols.
    app.settings_overlay.editing = null;
    app.status.set_setting(.{ .key = "model", .value = .{ .string = "openai-chatgpt/gpt-5" } });
    app.login_pending = true;
    const url = "https://auth.example.test/login?code=1234";
    @memcpy(app.login_url_bytes[0..url.len], url);
    app.login_url_len = @intCast(url.len);
    app.settings_overlay.show(.account);
    var narrow = Lines.init(arena, 60, .grapheme_cluster, .truecolor, pal);
    _ = try layout_settings_overlay(&narrow, &app, 14);
    const narrow_all = try test_strip_ansi(arena, narrow.output.writer.buffered());
    try testing.expect(std.mem.find(u8, narrow_all, "[5 Account]") != null);
    try testing.expect(std.mem.find(u8, narrow_all, "Waiting for sign-in") != null);
    try testing.expect(std.mem.find(u8, narrow_all, url) != null);
    try testing.expect(std.mem.find(u8, narrow_all, "Tab switch") != null);

    // 4. 1x1 viewport safety across every tab: never panics.
    for (std.enums.values(popup.SettingsTab)) |tab| {
        app.settings_overlay.show(tab);
        var tiny = Lines.init(arena, 1, .grapheme_cluster, .truecolor, pal);
        _ = try layout_settings_overlay(&tiny, &app, 1);
    }
}
fn test_strip_ansi(alloc: Allocator, raw: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < raw.len) {
        if (raw[i] == 0x1b and i + 1 < raw.len and raw[i + 1] == '[') {
            i += 2;
            while (i < raw.len and !(raw[i] >= '@' and raw[i] <= '~')) : (i += 1) {}
            if (i < raw.len) i += 1;
            continue;
        }
        try out.append(alloc, raw[i]);
        i += 1;
    }
    return out.items;
}

test "tui screen: subagents height<=3 empty and 1x1 viewport do not panic" {
    const testing = std.testing;
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var app = App.init(gpa, .{ .root = "/proj", .cwd = "/proj" }, "/proj", "/home/u");
    defer app.deinit();
    app.subagents.show();
    const pal = theme.palette(app.theme_preset);

    for ([_]u16{ 0, 1, 2, 3 }) |h| {
        var lines = Lines.init(arena, 40, .grapheme_cluster, .truecolor, pal);
        try layout_subagents(&lines, &app, h, 1000);
        try testing.expect(lines.lines.items.len > 0);
    }

    // Full draw at 1x1 viewport must never panic or underflow.
    var screen: Screen = .{};
    defer screen.deinit(gpa);
    var front = try cells.Buffer.init(gpa, 1, 1);
    defer front.deinit(gpa);
    var back = try cells.Buffer.init(gpa, 1, 1);
    defer back.deinit(gpa);
    const devnull = try std.Io.Dir.cwd().openFile(
        testing.io,
        "/dev/null",
        .{ .mode = .write_only },
    );
    defer devnull.close(testing.io);
    var terminal: tty.Tty = .{ .fd = devnull.handle };
    app.subagents.close();
    try screen.draw(arena, &terminal, &app, &front, &back, true, .wcwidth, .truecolor, 10, 1000);
    app.subagents.show();
    try screen.draw(arena, &terminal, &app, &front, &back, false, .wcwidth, .truecolor, 11, 1100);
}

test "tui screen: layout_chat separates consecutive cards with a blank row" {
    const testing = std.testing;
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var app = App.init(gpa, .{ .root = "/proj", .cwd = "/proj" }, "/proj", "/home/u");
    defer app.deinit();
    try app.timeline.load(arena, .{
        .snapshot_seq = 4,
        .session = .{ .id = "s_gap", .title = "Gap", .status = .idle, .last_seq = 4 },
        .items = &.{
            .{
                .id = "u1",
                .kind = .user_message,
                .status = .completed,
                .data = try std.json.parseFromSliceLeaky(
                    wire.Value,
                    arena,
                    "{\"text\":\"First question\"}",
                    .{},
                ),
            },
            .{
                .id = "a1",
                .kind = .agent_message,
                .status = .completed,
                .data = try std.json.parseFromSliceLeaky(
                    wire.Value,
                    arena,
                    "{\"text\":\"Assistant answer\"}",
                    .{},
                ),
            },
            .{
                .id = "t1",
                .kind = .tool_call,
                .status = .completed,
                .data = try std.json.parseFromSliceLeaky(
                    wire.Value,
                    arena,
                    "{\"tool\":\"bash\",\"args\":{\"command\":\"echo hi\"}," ++
                        "\"duration_ms\":142}",
                    .{},
                ),
            },
            .{
                .id = "n1",
                .kind = .notice,
                .status = .completed,
                .data = try std.json.parseFromSliceLeaky(
                    wire.Value,
                    arena,
                    "{\"text\":\"Notice body\"}",
                    .{},
                ),
            },
        },
    });

    var screen: Screen = .{};
    defer screen.deinit(gpa);
    var lines = Lines.init(arena, 79, .grapheme_cluster, .truecolor, theme.palette(.targino));
    _ = try layout_chat(&screen, &lines, &app, 100, 40, .off);

    var blank_rows: u32 = 0;
    for (0..lines.lines.items.len) |idx| {
        const plain = try test_strip_ansi(arena, lines.row_text(idx));
        if (std.mem.trim(u8, plain, " ").len == 0) blank_rows += 1;
    }
    try testing.expect(blank_rows >= 3);
}

test "tui screen: approval chips wrap cleanly at 50 cols without clipping Deny or Cancel" {
    const testing = std.testing;
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var app = App.init(gpa, .{ .root = "/proj", .cwd = "/proj" }, "/proj", "/home/u");
    defer app.deinit();
    var head: App.OpenRequest = .{
        .arena = .init(gpa),
        .id = "r_wrap",
        .kind = .command,
        .title = "Run build",
        .reason = "",
        .message = "",
        .options = &.{},
        .default_text = "",
        .decisions = .initMany(&.{ .once, .session, .project, .deny, .cancel }),
    };
    defer head.arena.deinit();

    var lines = Lines.init(arena, 50, .grapheme_cluster, .truecolor, theme.palette(.targino));
    _ = try layout_request(&lines, &app, &head, null, 24);
    const all = try test_strip_ansi(arena, lines.output.writer.buffered());
    try testing.expect(std.mem.find(u8, all, "[y] Allow once") != null);
    try testing.expect(std.mem.find(u8, all, "[n] Deny") != null);
    try testing.expect(std.mem.find(u8, all, "[Esc] Cancel") != null);
}

test "tui screen: tool card preserves [exit N] and duration while middle-clipping long subject" {
    const testing = std.testing;
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var app = App.init(gpa, .{ .root = "/proj", .cwd = "/proj" }, "/proj", "/home/u");
    defer app.deinit();
    try app.timeline.load(arena, .{
        .snapshot_seq = 1,
        .session = .{ .id = "s_dur", .title = "Dur", .status = .idle, .last_seq = 1 },
        .items = &.{.{
            .id = "t_bash",
            .kind = .tool_call,
            .status = .failed,
            .data = try std.json.parseFromSliceLeaky(
                wire.Value,
                arena,
                "{\"tool\":\"bash\",\"args\":{\"command\":\"zig build test_very_long_target_" ++
                    "name_that_exceeds_narrow_viewport_width\"}," ++
                    "\"output\":\"boom\\nCommand exited with code 2\\n\",\"duration_ms\":142}",
                .{},
            ),
        }},
    });

    var screen: Screen = .{};
    defer screen.deinit(gpa);
    var lines = Lines.init(arena, 55, .grapheme_cluster, .truecolor, theme.palette(.targino));
    _ = try layout_chat(&screen, &lines, &app, 100, 20, .off);
    const header = try test_strip_ansi(arena, lines.row_text(0));
    try testing.expect(std.mem.find(u8, header, "[exit 2]") != null);
    try testing.expect(std.mem.find(u8, header, "142ms") != null);
    try testing.expect(std.mem.find(u8, header, "…") != null);
}

test "tui screen: RowCache isolates transcripts across different subagent sessions" {
    const testing = std.testing;
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var app = App.init(gpa, .{ .root = "/proj", .cwd = "/proj" }, "/proj", "/home/u");
    defer app.deinit();
    app.subagents.replace(&.{
        .{ .session = "yw_sub1", .name = "first", .state = "done" },
        .{ .session = "yw_sub2", .name = "second", .state = "done" },
    });
    app.subagents.show();

    var screen: Screen = .{};
    defer screen.deinit(gpa);
    const pal = theme.palette(.targino);

    const page1: wire.ItemsResult = .{
        .items = &.{.{
            .id = "m1",
            .kind = .agent_message,
            .status = .completed,
            .data = try std.json.parseFromSliceLeaky(
                wire.Value,
                arena,
                "{\"text\":\"Output from subagent ONE\"}",
                .{},
            ),
        }},
    };
    try app.subagents.show_transcript(arena, 0, page1);
    var lines1 = Lines.init(arena, 79, .grapheme_cluster, .truecolor, pal);
    _ = try layout_chat(&screen, &lines1, &app, 100, 20, .off);
    const out1 = try test_strip_ansi(arena, lines1.output.writer.buffered());
    try testing.expect(std.mem.find(u8, out1, "Output from subagent ONE") != null);
    const inv_before = screen.row_cache.invalidations;

    const page2: wire.ItemsResult = .{
        .items = &.{.{
            .id = "m1",
            .kind = .agent_message,
            .status = .completed,
            .data = try std.json.parseFromSliceLeaky(
                wire.Value,
                arena,
                "{\"text\":\"Output from subagent TWO\"}",
                .{},
            ),
        }},
    };
    try app.subagents.show_transcript(arena, 1, page2);
    var lines2 = Lines.init(arena, 79, .grapheme_cluster, .truecolor, pal);
    _ = try layout_chat(&screen, &lines2, &app, 100, 20, .off);
    const out2 = try test_strip_ansi(arena, lines2.output.writer.buffered());
    try testing.expect(screen.row_cache.invalidations > inv_before);
    try testing.expect(std.mem.find(u8, out2, "Output from subagent TWO") != null);
    try testing.expect(std.mem.find(u8, out2, "Output from subagent ONE") == null);
}

test "tui screen: Home scroll maxInt(u32) does not overflow in chat or subagent transcript" {
    const testing = std.testing;
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var app = App.init(gpa, .{ .root = "/proj", .cwd = "/proj" }, "/proj", "/home/u");
    defer app.deinit();
    try app.timeline.load(arena, .{
        .snapshot_seq = 1,
        .session = .{ .id = "s_home", .title = "Home", .status = .idle, .last_seq = 1 },
        .items = &.{.{
            .id = "u1",
            .kind = .user_message,
            .status = .completed,
            .data = try std.json.parseFromSliceLeaky(
                wire.Value,
                arena,
                "{\"text\":\"Scroll to top\"}",
                .{},
            ),
        }},
    });

    var screen: Screen = .{};
    defer screen.deinit(gpa);
    var front = try cells.Buffer.init(gpa, 80, 24);
    defer front.deinit(gpa);
    var back = try cells.Buffer.init(gpa, 80, 24);
    defer back.deinit(gpa);
    const devnull = try std.Io.Dir.cwd().openFile(
        testing.io,
        "/dev/null",
        .{ .mode = .write_only },
    );
    defer devnull.close(testing.io);
    var terminal: tty.Tty = .{ .fd = devnull.handle };

    // Simulate Home in main chat.
    app.page_offset = std.math.maxInt(u32);
    try screen.draw(
        arena,
        &terminal,
        &app,
        &front,
        &back,
        true,
        .grapheme_cluster,
        .truecolor,
        10,
        1000,
    );
    try testing.expect(app.page_offset < std.math.maxInt(u32));

    // Simulate Home in subagent transcript.
    app.subagents.replace(&.{
        .{ .session = "yw_sub_home", .name = "worker", .state = "done" },
    });
    app.subagents.show();
    try app.subagents.show_transcript(arena, 0, .{
        .items = &.{.{
            .id = "m1",
            .kind = .agent_message,
            .status = .completed,
            .data = try std.json.parseFromSliceLeaky(
                wire.Value,
                arena,
                "{\"text\":\"Subagent output\"}",
                .{},
            ),
        }},
    });
    app.subagents.scroll = std.math.maxInt(u32);
    try screen.draw(
        arena,
        &terminal,
        &app,
        &front,
        &back,
        false,
        .grapheme_cluster,
        .truecolor,
        11,
        1100,
    );
    try testing.expect(app.subagents.scroll < std.math.maxInt(u32));
}

test "tui screen: fenced code blocks emit a single blank line before next block or card" {
    const testing = std.testing;
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Case 1: trailing fence before next card has exactly 1 blank line (not 2).
    var app = App.init(gpa, .{ .root = "/proj", .cwd = "/proj" }, "/proj", "/home/u");
    defer app.deinit();
    try app.timeline.load(arena, .{
        .snapshot_seq = 2,
        .session = .{ .id = "s_fence", .title = "Fence", .status = .idle, .last_seq = 2 },
        .items = &.{
            .{
                .id = "a1",
                .kind = .agent_message,
                .status = .completed,
                .data = try std.json.parseFromSliceLeaky(
                    wire.Value,
                    arena,
                    "{\"text\":\"```zig\\nconst a = 1;\\n```\"}",
                    .{},
                ),
            },
            .{
                .id = "t1",
                .kind = .tool_call,
                .status = .completed,
                .data = try std.json.parseFromSliceLeaky(
                    wire.Value,
                    arena,
                    "{\"tool\":\"bash\",\"args\":{\"command\":\"echo ok\"}}",
                    .{},
                ),
            },
        },
    });
    var screen: Screen = .{};
    defer screen.deinit(gpa);
    var lines = Lines.init(arena, 60, .grapheme_cluster, .truecolor, theme.palette(.targino));
    _ = try layout_chat(&screen, &lines, &app, 100, 30, .off);
    var consecutive_blanks: u32 = 0;
    var total_blanks: u32 = 0;
    for (0..lines.lines.items.len) |idx| {
        const plain = try test_strip_ansi(arena, lines.row_text(idx));
        if (std.mem.trim(u8, plain, " ").len == 0) {
            consecutive_blanks += 1;
            total_blanks += 1;
            try testing.expect(consecutive_blanks <= 1);
        } else {
            consecutive_blanks = 0;
        }
    }
    try testing.expectEqual(@as(u32, 1), total_blanks);

    // Case 2: ```\n\nNext and ```\nNext both emit exactly 1 blank line after closing fence.
    const pal = theme.palette(.targino);
    for ([_][]const u8{
        "```zig\nconst a = 1;\n```\n\nNext",
        "```zig\nconst a = 1;\n```\nNext",
    }) |md| {
        var md_lines = Lines.init(arena, 60, .grapheme_cluster, .truecolor, pal);
        try draw_agent_block(&md_lines, md, "", &.{});
        var blanks: u32 = 0;
        var run: u32 = 0;
        for (0..md_lines.lines.items.len) |idx| {
            const plain = try test_strip_ansi(arena, md_lines.row_text(idx));
            if (std.mem.trim(u8, plain, " ").len == 0) {
                blanks += 1;
                run += 1;
                try testing.expect(run <= 1);
            } else {
                run = 0;
            }
        }
        try testing.expectEqual(@as(u32, 1), blanks);
    }
}

test "tui screen: clip_middle preserves [exit 2] and duration for >512-char subjects" {
    const testing = std.testing;
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var app = App.init(gpa, .{ .root = "/proj", .cwd = "/proj" }, "/proj", "/home/u");
    defer app.deinit();
    const long_arg: [700]u8 = @splat('x');
    const json_data = try std.fmt.allocPrint(
        arena,
        "{{\"tool\":\"bash\",\"args\":{{\"command\":\"echo {s}_TAIL\"}}," ++
            "\"output\":\"err\\nCommand exited with code 2\\n\",\"duration_ms\":142}}",
        .{long_arg},
    );
    try app.timeline.load(arena, .{
        .snapshot_seq = 1,
        .session = .{ .id = "s_long", .title = "Long", .status = .idle, .last_seq = 1 },
        .items = &.{.{
            .id = "t_long",
            .kind = .tool_call,
            .status = .failed,
            .data = try std.json.parseFromSliceLeaky(wire.Value, arena, json_data, .{}),
        }},
    });

    var screen: Screen = .{};
    defer screen.deinit(gpa);
    var lines = Lines.init(arena, 60, .grapheme_cluster, .truecolor, theme.palette(.targino));
    _ = try layout_chat(&screen, &lines, &app, 100, 20, .off);
    const header = try test_strip_ansi(arena, lines.row_text(0));
    try testing.expect(std.mem.find(u8, header, "[exit 2]") != null);
    try testing.expect(std.mem.find(u8, header, "142ms") != null);
    try testing.expect(std.mem.find(u8, header, "…") != null);
    try testing.expect(std.mem.find(u8, header, "_TAIL") != null);
    try testing.expect(cells.display_width_capped(header, .grapheme_cluster, 200) <= 60);
}

test "tui screen: wrapped user card paints full width surface bg on every line" {
    const testing = std.testing;
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const width: u16 = 40;
    const pal = theme.palette(.targino);
    var lines = Lines.init(arena, width, .grapheme_cluster, .truecolor, pal);
    try draw_user_card(
        &lines,
        "This user message is deliberately long enough to wrap across at least " ++
            "three lines in a 40-col viewport.",
    );
    try testing.expect(lines.lines.items.len >= 3);

    var buf = try cells.Buffer.init(gpa, width, @intCast(lines.lines.items.len));
    defer buf.deinit(gpa);
    paint_lines(&buf, &lines, 0, lines.lines.items.len, 0);
    for (0..lines.lines.items.len) |row| {
        const idx = buf.index(width - 1, @intCast(row));
        try testing.expectEqual(pal.surface, buf.cells.items(.style)[idx].bg);
    }
}

test "tui screen: tabs expand to 4 spaces in highlighted read output and plain text" {
    const testing = std.testing;
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const pal = theme.palette(.targino);
    const body =
        "text[2\t]{line\ttext:raw}:\n" ++
        "  1028#7a\tfunction foo()\n" ++
        "  1029#3a\t\tlocal s = 1\n";
    const fn_start: u32 = @intCast(std.mem.find(u8, body, "function").?);
    const local_start: u32 = @intCast(std.mem.find(u8, body, "local").?);
    const spans = [_]timeline.CodeSpan{
        .{ .start = fn_start, .len = "function".len, .role = .keyword },
        .{ .start = local_start, .len = "local".len, .role = .keyword },
    };

    var lines = Lines.init(arena, 80, .grapheme_cluster, .truecolor, pal);
    try draw_highlighted_lines(&lines, body, &spans, 10, true, 0, pal.text);
    try testing.expectEqual(@as(usize, 3), lines.lines.items.len);

    const row0 = try test_strip_ansi(arena, lines.row_text(0));
    const row1 = try test_strip_ansi(arena, lines.row_text(1));
    const row2 = try test_strip_ansi(arena, lines.row_text(2));
    try testing.expect(std.mem.startsWith(u8, row0, "text[2    ]{line    text:raw}:"));
    try testing.expect(std.mem.startsWith(u8, row1, "  1028#7a    function foo()"));
    try testing.expect(std.mem.startsWith(u8, row2, "  1029#3a        local s = 1"));

    // Highlight offsets stay aligned with the original bytes across tab expansion.
    var buf = try cells.Buffer.init(gpa, 80, 3);
    defer buf.deinit(gpa);
    paint_lines(&buf, &lines, 0, 3, 0);
    const kw_color = pal.code.get(.keyword);
    const fn_col: u16 = @intCast("  1028#7a    ".len);
    const local_col: u16 = @intCast("  1029#3a        ".len);
    try testing.expectEqual(kw_color, buf.cells.items(.style)[buf.index(fn_col, 1)].fg);
    try testing.expectEqual(kw_color, buf.cells.items(.style)[buf.index(local_col, 2)].fg);

    // Plain output and width measurement also expand tabs to 4 columns.
    var plain_lines = Lines.init(arena, 40, .grapheme_cluster, .truecolor, pal);
    try testing.expectEqual(@as(u16, 1 + 4 + 1), plain_lines.measure("a\tb"));
    try plain_lines.put("a\tb", .{ .fg = pal.text }, false);
    try plain_lines.newline();
    const plain_row = try test_strip_ansi(arena, plain_lines.row_text(0));
    try testing.expectEqualStrings("a    b", plain_row);
}

test "tui screen: a running script is laid out once for each source, not for each frame" {
    const testing = std.testing;
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var data: Writer.Allocating = .init(arena);
    try data.writer.writeAll("{\"tool\":\"codemode\",\"args\":{\"code\":\"");
    for (0..2000) |index| try data.writer.print("text({d})\\n", .{index});
    try data.writer.writeAll("\"}}");
    var app = App.init(gpa, .{ .root = "/proj", .cwd = "/proj" }, "/proj", "/home/u");
    defer app.deinit();
    try app.timeline.load(arena, .{
        .snapshot_seq = 1,
        .session = .{ .id = "s_long", .title = "Long", .status = .running, .last_seq = 1 },
        .items = &.{.{
            .id = "s1",
            .kind = .tool_call,
            .status = .running,
            .data = try std.json.parseFromSliceLeaky(wire.Value, arena, data.written(), .{}),
        }},
    });
    app.tools_expanded = true;
    app.scripts_full = true;

    var screen: Screen = .{};
    defer screen.deinit(gpa);
    // Each second draws the card of a running call again.
    for (100..104) |now_s| {
        var lines: Lines = .init(arena, 80, .grapheme_cluster, .truecolor, theme.palette(.targino));
        _ = try layout_chat(&screen, &lines, &app, @intCast(now_s), 24, .off);
        try testing.expect(lines.lines.items.len >= 2000);
    }
    try testing.expectEqual(1, screen.scripts.formatted);
}

/// A chat of script cards, laid out as rows of plain text.
const ScriptScene = struct {
    arena: Allocator,
    app: App,
    screen: Screen = .{},
    items: std.ArrayList(wire.Item) = .empty,

    fn init(arena: Allocator) ScriptScene {
        const folders: wire.SessionCreateParams = .{ .root = "/proj", .cwd = "/proj" };
        return .{
            .arena = arena,
            .app = .init(std.testing.allocator, folders, "/proj", "/home/u"),
        };
    }

    fn deinit(scene: *ScriptScene) void {
        scene.screen.deinit(std.testing.allocator);
        scene.app.deinit();
    }

    fn add(scene: *ScriptScene, id: []const u8, status: wire.ItemStatus, data: []const u8) !void {
        try scene.items.append(scene.arena, .{
            .id = id,
            .kind = .tool_call,
            .status = status,
            .data = try std.json.parseFromSliceLeaky(wire.Value, scene.arena, data, .{}),
        });
    }

    /// A script of `code_lines` lines, `text(1)` and so on, with `fields` after its arguments.
    fn add_script(
        scene: *ScriptScene,
        id: []const u8,
        status: wire.ItemStatus,
        code_lines: u32,
        fields: []const u8,
    ) !void {
        var data: Writer.Allocating = .init(scene.arena);
        try data.writer.writeAll("{\"tool\":\"codemode\",\"args\":{\"code\":\"");
        for (1..code_lines + 1) |line| try data.writer.print("text({d})\\n", .{line});
        try data.writer.print("\"}}{s}}}", .{fields});
        try scene.add(id, status, data.written());
    }

    fn add_reads(scene: *ScriptScene, parent: []const u8, count: u32) !void {
        for (1..count + 1) |index| {
            const id = try scene.arena.print("{s}_{d}", .{ parent, index });
            try scene.add(id, .completed, try scene.arena.print(
                "{{\"tool\":\"read\",\"parent\":\"{s}\",\"args\":{{\"path\":\"f{d}.zig\"}}}}",
                .{ parent, index },
            ));
        }
    }

    fn load(scene: *ScriptScene) !void {
        try scene.app.timeline.load(scene.arena, .{
            .snapshot_seq = 1,
            .session = .{ .id = "s_script", .title = "Script", .status = .idle, .last_seq = 1 },
            .items = scene.items.items,
        });
    }

    fn rows_of(scene: *ScriptScene, screen: *Screen, width: u16) ![]const []const u8 {
        const palette = theme.palette(.targino);
        var lines: Lines = .init(scene.arena, width, .grapheme_cluster, .truecolor, palette);
        _ = try layout_chat(screen, &lines, &scene.app, 100, 1000, .off);
        const rows = try scene.arena.alloc([]const u8, lines.lines.items.len);
        for (rows, 0..) |*row, index| {
            row.* = try test_strip_ansi(scene.arena, lines.row_text(index));
            try std.testing.expect(std.unicode.utf8ValidateSlice(row.*));
            try std.testing.expect(lines.measure(row.*) <= width);
        }
        return rows;
    }

    /// The rows as the client draws them, which are also the rows of a client with no cache.
    fn draw(scene: *ScriptScene, width: u16) ![]const []const u8 {
        const warm = try scene.rows_of(&scene.screen, width);
        var cold_screen: Screen = .{};
        defer cold_screen.deinit(std.testing.allocator);
        const cold = try scene.rows_of(&cold_screen, width);
        try std.testing.expectEqual(cold.len, warm.len);
        for (cold, warm) |expected, actual| try std.testing.expectEqualStrings(expected, actual);
        return warm;
    }
};

fn test_rows_with(rows: []const []const u8, needle: []const u8) u32 {
    var count: u32 = 0;
    for (rows) |row| count += @intFromBool(std.mem.find(u8, row, needle) != null);
    return count;
}

fn test_row_of(rows: []const []const u8, needle: []const u8) !usize {
    for (rows, 0..) |row, index| {
        if (std.mem.find(u8, row, needle) != null) return index;
    }
    std.debug.print("no row with: {s}\n", .{needle});
    for (rows) |row| std.debug.print("|{s}|\n", .{row});
    return error.MissingRow;
}

test "tui script card: a closed card keeps its state, its sign and its chevron at each width" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const Case = struct { status: wire.ItemStatus, fields: []const u8, end: []const u8 };
    const cases = [_]Case{
        .{ .status = .running, .fields = "", .end = "running … ▸" },
        .{ .status = .completed, .fields = "", .end = " ✓ ▸" },
        .{ .status = .failed, .fields = "", .end = "failed ✗ ▸" },
        .{
            .status = .failed,
            .fields = ",\"result\":{\"stop_reason\":\"timed_out\"}",
            .end = "timed out ✗ ▸",
        },
        .{
            .status = .failed,
            .fields = ",\"result\":{\"stop_reason\":\"run_limit\"}",
            .end = "limit reached ✗ ▸",
        },
        .{
            .status = .failed,
            .fields = ",\"result\":{\"stop_reason\":\"cancelled\"}",
            .end = "stopped ■ ▸",
        },
    };
    for (cases) |case| {
        errdefer std.debug.print("{s}\n", .{case.end});
        var scene: ScriptScene = .init(arena_state.allocator());
        defer scene.deinit();
        try scene.add_script("s1", case.status, 1, case.fields);
        const subject = "漢字の長い名前/漢字の長い名前/" ++
            "漢字の長い名前/漢字の長い名前.zig";
        try scene.add("c1", .completed, "{\"tool\":\"read\",\"parent\":\"s1\"," ++
            "\"args\":{\"path\":\"" ++ subject ++ "\"}}");
        try scene.load();
        const wide = try scene.draw(200);
        try testing.expectEqual(1, wide.len);
        try testing.expectEqual(1, test_rows_with(wide, subject));
        for ([_]u16{ 79, 40 }) |width| {
            const rows = try scene.draw(width);
            try testing.expectEqual(1, rows.len);
            const shown = std.mem.trimEnd(u8, rows[0], " ");
            // The count of calls goes first when the row is narrow.
            const live = case.status == .running and width == 79;
            const end = if (live) "running · 1 call … ▸" else case.end;
            try testing.expect(std.mem.endsWith(u8, shown, end));
            try testing.expect(std.mem.startsWith(u8, shown, "≡ Script "));
        }
        const again = try scene.draw(200);
        try testing.expectEqualStrings(wide[0], again[0]);
    }
}

test "tui script card: passed cards make a list, and a failure has a blank row on both sides" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var scene: ScriptScene = .init(arena);
    defer scene.deinit();
    for (0..10) |index| {
        try scene.add_script(try arena.print("s{d}", .{index}), .completed, 1, "");
    }
    try scene.load();
    try testing.expectEqual(10, (try scene.draw(79)).len);

    const error_text = ",\"error\":\"[script error]\\nno x\"";
    try scene.add_script("f", .failed, 1, error_text);
    try scene.add_script("after", .completed, 1, "");
    try scene.add("b", .completed, "{\"tool\":\"bash\",\"args\":{\"command\":\"echo hi\"}}");
    try scene.load();
    const rows = try scene.draw(79);
    const failed = try test_row_of(rows, "failed ✗ ▸");
    try testing.expectEqual(11, failed);
    try testing.expectEqualStrings("", std.mem.trim(u8, rows[10], " "));
    try testing.expectEqual(failed + 1, try test_row_of(rows, "no x"));
    try testing.expectEqualStrings("", std.mem.trim(u8, rows[failed + 2], " "));
    // A card of another kind keeps its blank row.
    try testing.expectEqualStrings("", std.mem.trim(u8, rows[failed + 4], " "));
    try testing.expectEqual(failed + 5, try test_row_of(rows, "echo hi"));
}

test "tui script card: the count has all calls, while the script runs and after it" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    for ([_]wire.ItemStatus{ .running, .completed }) |status| {
        var scene: ScriptScene = .init(arena_state.allocator());
        defer scene.deinit();
        try scene.add_script("s1", status, 1, "");
        try scene.add_reads("s1", 200);
        try scene.load();
        const count = if (status == .running) "200 calls" else "200 reads";
        try testing.expectEqual(1, test_rows_with(try scene.draw(79), count));
        scene.app.tools_expanded = true;
        _ = try test_row_of(try scene.draw(79), "Executed calls (200) · newest 8");
    }
}

test "tui script card: a closed failure shows its reason and the statement that failed" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const error_text = ",\"error\":\"my output\\nmore\\n\\n[stopped]\\ntimed out after 30 s\"";
    const Case = struct { line: u32, rows: u32 };
    for ([_]Case{ .{ .line = 30, .rows = 3 }, .{ .line = 0, .rows = 2 } }) |case| {
        var scene: ScriptScene = .init(arena_state.allocator());
        defer scene.deinit();
        try scene.add_script("s1", .failed, 60, try arena_state.allocator().print(
            ",\"result\":{{\"stop_reason\":\"timed_out\",\"error_line\":{d}}}{s}",
            .{ case.line, error_text },
        ));
        try scene.load();
        const rows = try scene.draw(79);
        try testing.expectEqual(case.rows, rows.len);
        try testing.expectEqualStrings(
            "    timed out after 30 s",
            std.mem.trimEnd(u8, rows[1], " "),
        );
        try testing.expectEqual(0, test_rows_with(rows, "my output"));
        if (case.line > 0) {
            try testing.expectEqualStrings("  ▌ text(30)", std.mem.trimEnd(u8, rows[2], " "));
        }
    }
}

test "tui script card: the statement that failed has its mark on each line of a long table" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const name = @as([40]u8, @splat('n'));
    var scene: ScriptScene = .init(arena);
    defer scene.deinit();
    try scene.add("s1", .failed, "{\"tool\":\"codemode\",\"args\":{\"code\":\"local a = 1\\n" ++
        "text(git{x='" ++ name ++ "',y='" ++ name ++ "'})\"}," ++
        "\"result\":{\"error_line\":2},\"error\":\"boom\"}");
    try scene.load();
    const closed = try scene.draw(79);
    try testing.expectEqual(5, closed.len);
    const preview = [_][]const u8{
        "  ▌ text(git{",
        "  ▌   x = '" ++ name ++ "',",
        "  ▌   y = '" ++ name ++ "' …",
    };
    for (preview, closed[2..]) |expected, row| {
        try testing.expectEqualStrings(expected, std.mem.trimEnd(u8, row, " "));
    }
    scene.app.tools_expanded = true;
    try testing.expectEqual(4, test_rows_with(try scene.draw(79), "▌"));
}

test "tui script card: an open card has code, calls and output, cut until Alt+A" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var scene: ScriptScene = .init(arena);
    defer scene.deinit();
    var output: Writer.Allocating = .init(arena);
    for (1..201) |line| try output.writer.print("out {d}\\n", .{line});
    const fields = try arena.print(",\"output\":\"{s}\"", .{output.written()});
    try scene.add_script("s1", .completed, 60, fields);
    try scene.add_reads("s1", 40);
    try scene.load();
    scene.app.tools_expanded = true;

    const cut = try scene.draw(79);
    const code = try test_row_of(cut, "Code · 40 of 60 lines");
    const calls = try test_row_of(cut, "Executed calls (40) · newest 8");
    const output_at = try test_row_of(cut, "Output · last 16 of 200 lines");
    try testing.expectEqual(code + 1 + 40, calls);
    try testing.expectEqual(calls + 1 + 8, output_at);
    try testing.expectEqual(40, test_rows_with(cut, "text("));
    try testing.expectEqual(output_at + 1, try test_row_of(cut, "out 185"));
    // The hints are the last row.
    try testing.expectEqual(output_at + 1 + 16 + 1, cut.len);
    try testing.expectEqual(cut.len - 1, try test_row_of(cut, "Alt+A show all"));

    // The rows are the rows of a cold cache after each switch and each width.
    scene.app.scripts_full = true;
    for ([_]u16{ 79, 60, 79 }) |width| {
        const full = try scene.draw(width);
        try testing.expectEqual(60, test_rows_with(full, "text("));
        try testing.expectEqual(40, test_rows_with(full, ".zig"));
        try testing.expectEqual(200, test_rows_with(full, "out "));
        _ = try test_row_of(full, "Alt+A show less");
    }
    scene.app.scripts_full = false;
    try testing.expectEqual(cut.len, (try scene.draw(79)).len);
}

test "tui script card: one row of hints for all open cards, under the newest one" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var scene: ScriptScene = .init(arena_state.allocator());
    defer scene.deinit();
    scene.app.tools_expanded = true;
    try scene.add_script("s1", .completed, 1, "");
    try scene.load();
    try testing.expectEqual(1, test_rows_with(try scene.draw(79), "Alt+C copy code"));
    // The older card is in the cache with its hints, and must lose them.
    try scene.add_script("s2", .completed, 1, "");
    try scene.load();
    const rows = try scene.draw(79);
    try testing.expectEqual(1, test_rows_with(rows, "Alt+C copy code"));
    try testing.expectEqual(rows.len - 1, try test_row_of(rows, "Alt+C copy code"));
    // Nothing is cut, so no key shows more.
    try testing.expectEqual(0, test_rows_with(rows, "Alt+A"));
}

test "tui script card: an empty output has a row after the end, and none while the script runs" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const Case = struct { status: wire.ItemStatus, fields: []const u8, rows: u32 };
    const cases = [_]Case{
        .{ .status = .completed, .fields = ",\"output\":\"(no output)\"", .rows = 1 },
        .{ .status = .completed, .fields = "", .rows = 1 },
        .{ .status = .running, .fields = "", .rows = 0 },
    };
    for (cases) |case| {
        var scene: ScriptScene = .init(arena_state.allocator());
        defer scene.deinit();
        scene.app.tools_expanded = true;
        try scene.add_script("s1", case.status, 1, case.fields);
        try scene.load();
        const rows = try scene.draw(79);
        try testing.expectEqual(case.rows, test_rows_with(rows, "Output (none)"));
        try testing.expectEqual(case.rows, test_rows_with(rows, "Output"));
        try testing.expectEqual(0, test_rows_with(rows, "Executed calls"));
    }
}

test "tui script card: a long line is cut at the width, and draws in full when it wraps" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var scene: ScriptScene = .init(arena);
    defer scene.deinit();
    var long: Writer.Allocating = .init(arena);
    for (0..2500) |_| try long.writer.writeAll("漢");
    try scene.add_script("s1", .completed, 1, try arena.print(
        ",\"output\":\"{s}\"",
        .{long.written()},
    ));
    try scene.load();
    scene.app.tools_expanded = true;
    try testing.expectEqual(1, test_rows_with(try scene.draw(79), "漢"));
    scene.app.script_wrap = true;
    var count: usize = 0;
    for (try scene.draw(79)) |row| count += std.mem.count(u8, row, "漢");
    try testing.expectEqual(2500, count);
}
