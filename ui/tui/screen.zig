//! Lay out the chat in terminal cells. Write displaced chat lines to the primary scrollback.
const std = @import("std");
const client_file = @import("ymir_client");
const markdown = client_file.markdown;
const timeline = client_file.timeline;
const status_file = client_file.status;
const wire = client_file.wire;
const usage_format = client_file.usage_format;
const ProviderUsage = client_file.ProviderUsage;
const App = @import("app.zig");
const Subagents = @import("subagents.zig");
const popup = @import("popup.zig");
const cells = @import("cells.zig");
const diff = @import("diff.zig");
const theme = @import("theme.zig");
const tty = @import("tty.zig");
const activity = @import("activity.zig");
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
const COLLAPSE_CODEMODE_LINES: usize = 4;
const COLLAPSE_OUTPUT_LINES: usize = 6;
const COLLAPSE_DIFF_LINES: usize = 12;
const EXPANDED_LINES_MAX: usize = 200;
const NESTED_CHILDREN_MAX: usize = 64;
pub const KEY_HINT_LINE =
    "/ commands · ? help · Ctrl+O tools · Ctrl+L model · Ctrl+S subagents · F3 usage";
/// The chat line while the snapshot of the session has not come.
const LOADING_LINE = "Loading session…";
/// Chat lines laid out past the visible rows, so a small scroll finds them.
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
    /// The grapheme in `Lines.cell_text`; length 0: a blank.
    text_start: u32,
    text_len: u8,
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

const LinkSpan = struct {
    start: u32,
    end: u32,
    url: []const u8,
};

const StyledText = struct {
    bytes: []const u8,
    plain: Style,
    styles: []const Style = &.{},
    links: []const LinkSpan = &.{},
    base_offset: usize = 0,

    fn slice(text: StyledText, start: usize, end: usize) StyledText {
        return .{
            .bytes = text.bytes[start..end],
            .plain = text.plain,
            .styles = if (text.styles.len == 0) &.{} else text.styles[start..end],
            .links = text.links,
            .base_offset = text.base_offset + start,
        };
    }

    fn link_at(text: StyledText, local_offset: usize) []const u8 {
        if (text.links.len == 0) return "";
        const pos = text.base_offset + local_offset;
        for (text.links) |span| {
            if (pos >= span.start and pos < span.end) return span.url;
        }
        return "";
    }
};

const Lines = struct {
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
    active_link: []const u8 = "",
    width: u16,
    column: u16 = 0,
    key: Key = .{ .item = 0, .part = 0 },

    fn init(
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
        lines.active_link = "";
        lines.column = 0;
    }

    fn record_blank(lines: *Lines, x: u16, style: Style) !void {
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
        const start: u32 = @intCast(lines.cell_text.items.len);
        try lines.cell_text.appendSlice(arena, grapheme.slice());
        try lines.cells.append(arena, .{
            .x = x,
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

    fn apply_style(lines: *Lines, style: Style) !void {
        lines.style = try theme.write_sgr(&lines.output.writer, lines.style, style, lines.depth);
    }

    fn apply_link(lines: *Lines, url: []const u8) !void {
        if (std.mem.eql(u8, lines.active_link, url)) return;
        const w = &lines.output.writer;
        if (lines.active_link.len > 0) try theme.write_link_close(w);
        if (url.len > 0) try theme.write_link_open(w, url);
        lines.active_link = url;
    }

    fn newline(lines: *Lines) !void {
        const w = &lines.output.writer;
        if (lines.active_link.len > 0) {
            try theme.write_link_close(w);
            lines.active_link = "";
        }
        if (!lines.style.eql(.{})) {
            try w.writeAll(RESET);
            lines.style = .{};
        }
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

    fn put_spaces(lines: *Lines, count: u16, style: Style) !void {
        const limit = @min(count, lines.width -| lines.column);
        if (limit == 0) return;
        try lines.apply_style(style);
        try lines.output.writer.splatByteAll(' ', limit);
        for (0..limit) |offset| {
            try lines.record_blank(lines.column + @as(u16, @intCast(offset)), style);
        }
        lines.column += limit;
    }

    fn put_repeat(lines: *Lines, glyph: []const u8, count: u16, style: Style) !void {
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

    fn put(lines: *Lines, bytes: []const u8, style: Style, wrap: bool) !void {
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
        var segmenter: cells.Segmenter = .{ .text = text.bytes, .method = lines.method };
        for (0..text.bytes.len) |_| {
            const offset = segmenter.position;
            const grapheme = segmenter.next() orelse break;
            const effective_indent = indent orelse 0;
            if (grapheme.width > lines.width -| effective_indent) {
                if (indent == null) break;
                continue;
            }
            if (lines.column + grapheme.width > lines.width) {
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

    fn put_grapheme(lines: *Lines, grapheme: *const cells.Grapheme, style: Style) !void {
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
        return @intCast(cells.display_width_capped(text, lines.method, lines.width));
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
        assert(indent <= lines.width);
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
            if (spaces_width + word_width > lines.width -| lines.column) {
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
            const style: Style = switch (part.kind) {
                .bold => .{ .fg = lines.palette.strong, .bg = plain.bg, .mods = .{ .bold = true } },
                .italic => .{ .fg = plain.fg, .bg = plain.bg, .mods = .{ .italic = true } },
                .strike => .{
                    .fg = lines.palette.muted,
                    .bg = plain.bg,
                    .mods = .{ .strike = true },
                },
                .code, .path => .{ .fg = lines.palette.inline_code, .bg = plain.bg },
                .link => .{
                    .fg = lines.palette.accent,
                    .bg = plain.bg,
                    .mods = .{ .underline = .single },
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
        var span_idx = first_span_at(spans, base_offset);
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
    thinking_shown: bool = false,
    subagent_transcript: bool = false,

    pub fn eql(a: CacheContext, b: CacheContext) bool {
        return std.meta.eql(a, b);
    }
};

const CachedCell = struct {
    x: u16,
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
    pub const SLOTS = 64;
    const BYTES_MAX: usize = 512 << 10;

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
        dst.active_link = "";
    }
};

exported: ?Key = null,
session_serial: u32 = 0,
row_cache: RowCache = .{},

pub fn deinit(screen: *Screen, gpa: Allocator) void {
    screen.row_cache.deinit(gpa);
}

fn row_bytes(row: timeline.RowView) usize {
    return @min(row.body.len, BODY_BYTES_MAX) + @min(row.extra.len, BODY_BYTES_MAX) + 512;
}

fn hash_str(h: *std.hash.Wyhash, s: []const u8) void {
    const len: u64 = s.len;
    h.update(std.mem.asBytes(&len));
    h.update(s);
}

fn hash_row_fields(h: *std.hash.Wyhash, row: timeline.RowView) void {
    h.update(std.mem.asBytes(&row.index));
    const kind = @backingInt(row.kind);
    const state = @backingInt(row.state);
    h.update(std.mem.asBytes(&kind));
    h.update(std.mem.asBytes(&state));
    hash_str(h, row.id);
    hash_str(h, row.title);
    hash_str(h, row.body);
    hash_str(h, row.extra);
    hash_str(h, row.block);
    hash_str(h, row.subject);
    hash_str(h, row.patch);
    hash_str(h, row.tool_verb);
    hash_str(h, row.executed);
    h.update(std.mem.sliceAsBytes(row.body_code));
    h.update(std.mem.sliceAsBytes(row.block_code));
    h.update(std.mem.sliceAsBytes(row.patch_code));
    switch (row.detail) {
        .tool => |t| {
            h.update(&.{1});
            const verb = @backingInt(t.verb);
            const block_kind = @backingInt(t.block_kind);
            h.update(std.mem.asBytes(&verb));
            h.update(std.mem.asBytes(&block_kind));
            h.update(std.mem.asBytes(&t.retained));
            h.update(std.mem.asBytes(&t.duration_ms));
            h.update(std.mem.asBytes(&t.parent));
            h.update(std.mem.asBytes(&t.depth));
            h.update(std.mem.asBytes(&t.is_message));
        },
        .command => |cmd| {
            h.update(&.{2});
            h.update(std.mem.asBytes(&cmd.exit));
            h.update(std.mem.asBytes(&cmd.exclude));
        },
        .compaction => |comp| {
            h.update(&.{3});
            h.update(std.mem.asBytes(&comp.tokens_before));
            h.update(std.mem.asBytes(&comp.tokens_after));
            const red = @backingInt(comp.reduction_kind);
            h.update(std.mem.asBytes(&red));
        },
        .notice => |notice| {
            h.update(&.{4});
            const level = @backingInt(notice.level);
            const code = @backingInt(notice.code);
            h.update(std.mem.asBytes(&level));
            h.update(std.mem.asBytes(&code));
        },
        else => h.update(&.{0}),
    }
}

/// Computes a content fingerprint for `row` (and any nested tool children). Returns null when the
/// row or any of its nested children is still live (`running` / `pending`) and must not be cached.
fn row_cache_fingerprint(
    source: *const timeline.Timeline,
    row: timeline.RowView,
    count: u32,
) ?u64 {
    if (row.state == .running or row.state == .pending) return null;
    var h = std.hash.Wyhash.init(0);
    hash_row_fields(&h, row);
    if (row.kind == .tool_call) {
        var nested: usize = 0;
        for (row.index + 1..count) |idx| {
            const child = source.row(@intCast(idx));
            if (child.kind != .tool_call or child.detail != .tool) continue;
            const parent = child.detail.tool.parent.get() orelse continue;
            if (parent != row.index) continue;
            if (child.state == .running or child.state == .pending) return null;
            hash_row_fields(&h, child);
            nested += 1;
            if (nested >= NESTED_CHILDREN_MAX) break;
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

/// Lays out the last rows: `lines_wanted` lines at least, and the lines `spool` may still
/// send to the scrollback. Returns the first row that may still change.
fn layout_chat(
    screen: *Screen,
    lines: *Lines,
    app: *const App,
    now_s: i64,
    lines_wanted: u32,
    spool_from: Spool,
) !u32 {
    const source = app.chat_timeline();
    const count = source.row_count();
    var first = count;
    var bytes: usize = 0;
    for (0..@min(count, CHAT_ITEMS_MAX)) |_| {
        bytes += row_bytes(source.row(first - 1));
        if (bytes > CHAT_BYTES_MAX) break;
        first -= 1;
    }
    var stable_end = count;
    for (first..count) |index| {
        const row = source.row(@intCast(index));
        if (row.state == .running or row.state == .pending) {
            stable_end = @min(stable_end, row.index);
        }
    }
    screen.row_cache.sync_context(.{
        .session_serial = app.session_serial,
        .width = lines.width,
        .method = lines.method,
        .depth = lines.depth,
        .theme_preset = app.theme_preset,
        .tools_expanded = app.tools_expanded,
        .thinking_shown = app.thinking_shown,
        .subagent_transcript = app.subagents.open and app.subagents.view == .transcript,
    });
    const now_ms = now_s * 1000;
    // Measure the rows from the end: the rows above the start would not show.
    const arena = lines.output.allocator;
    var measure = Lines.init(arena, lines.width, lines.method, lines.depth, lines.palette);
    const lines_max = lines_wanted + SCROLLBACK_LINES_MAX;
    var start = count;
    var measured: u32 = 0;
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
        const fp = if (start < stable_end) row_cache_fingerprint(source, row, count) else null;
        if (fp) |fingerprint| {
            if (screen.row_cache.lookup(row.index, fingerprint)) |cached| {
                measured += cached.lines_len;
                continue;
            }
        }
        measure.reset();
        measure.key = .{ .item = row.index, .part = 0 };
        try draw_row(&measure, app, row, first, count, now_ms);
        if (fp) |fingerprint| {
            try screen.row_cache.store(app.gpa, row.index, fingerprint, &measure);
        }
        measured += @intCast(measure.lines.items.len);
    }
    for (start..count) |index| {
        const row = source.row(@intCast(index));
        if (nested_child(row, first)) continue;
        const fp = if (index < stable_end) row_cache_fingerprint(source, row, count) else null;
        if (fp) |fingerprint| {
            if (screen.row_cache.lookup(row.index, fingerprint)) |cached| {
                try screen.row_cache.emit(cached, lines, row.index);
                screen.row_cache.hits += 1;
                continue;
            }
        }
        screen.row_cache.misses += 1;
        lines.key = .{ .item = row.index, .part = 0 };
        try draw_row(lines, app, row, first, count, now_ms);
    }
    if (app.loading_session()) {
        lines.key = .{ .item = count, .part = 0 };
        try lines.put(LOADING_LINE, lines.s_dim(), false);
        try lines.newline();
    }
    if (app.notice().len > 0) {
        lines.key = .{ .item = count, .part = 1 };
        try lines.put(app.notice(), lines.s_dim(), false);
        try lines.newline();
    }
    return stable_end;
}
fn draw_row(
    lines: *Lines,
    app: *const App,
    row: timeline.RowView,
    first: u32,
    count: u32,
    now_ms: i64,
) !void {
    const body = markdown.clip_utf8(row.body, BODY_BYTES_MAX);
    switch (row.kind) {
        .user_message => {
            if (body.len == 0) return;
            try draw_user_card(lines, body);
        },
        .agent_message => {
            if (body.len == 0 and row.extra.len == 0) return;
            try draw_agent_block(lines, body, row.extra, row.body_code);
        },
        .tool_call => try draw_tool_card(lines, app, row, body, first, count, now_ms),
        .command => try draw_command_card(lines, app, row, body),
        .reasoning => try draw_reasoning(lines, body, app.thinking_shown),
        .notice, .compaction, .request => {
            if (row.kind == .request and row.state != .running) return;
            try draw_notice_card(lines, row, body);
        },
        else => return,
    }
}

/// A thinking row: muted and dim. Collapsed, it is one line with the first line of the text;
/// Ctrl+T shows the whole text of every thinking row.
fn draw_reasoning(lines: *Lines, body: []const u8, shown: bool) !void {
    const text = std.mem.trim(u8, body, " \t\r\n");
    if (text.len == 0) return;
    const style = lines.s_dim();
    if (!shown) {
        const first_end = std.mem.findScalar(u8, text, '\n') orelse text.len;
        try lines.put("▸ Thinking · ", style, false);
        try lines.put(std.mem.trimEnd(u8, text[0..first_end], "\r"), style, false);
        try lines.newline();
        return;
    }
    try lines.put("▾ Thinking", style, false);
    try lines.newline();
    const indent: u16 = if (lines.width > 4) 2 else 0;
    var source = std.mem.splitScalar(u8, text, '\n');
    for (0..text.len + 1) |_| {
        const line = std.mem.trimEnd(u8, source.next() orelse break, "\r");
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

fn draw_tool_card(
    lines: *Lines,
    app: *const App,
    row: timeline.RowView,
    body: []const u8,
    first: u32,
    count: u32,
    now_ms: i64,
) !void {
    const tool = if (row.detail == .tool) row.detail.tool else timeline.Tool{};
    if (tool.verb == .codemode) {
        return draw_codemode_card(lines, app, row, body, first, count, now_ms);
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
    try lines.put(state_icon(row.state), icon_style, false);
    try lines.put(" ", .{ .bg = bg }, false);
    const verb_label = if (row.tool_verb.len > 0) row.tool_verb else row.title;
    try lines.put(verb_label, verb_style, false);

    const subj_end = std.mem.findAny(u8, row.subject, "\r\n") orelse row.subject.len;
    const subject = row.subject[0..subj_end];
    if (subject.len > 0 and lines.column + 1 < lines.width) {
        try lines.put(" ", .{ .bg = bg }, false);
        try lines.put(subject, .{ .fg = lines.palette.text, .bg = bg }, false);
    }

    if ((tool.verb == .bash or tool.verb == .shell_list) and
        (row.state == .completed or row.state == .failed) and
        (body.len > 0 or row.state == .failed))
    {
        const badge: []const u8 = if (row.state == .completed) "exit 0" else "exit 1";
        const badge_fg = if (row.state == .completed)
            lines.palette.success
        else
            lines.palette.danger;
        if (lines.column + badge.len + 2 <= lines.width) {
            try lines.put("  ", .{ .bg = bg }, false);
            try lines.put(badge, .{ .fg = badge_fg, .bg = bg, .mods = .{ .bold = true } }, false);
        }
    }

    var dur_buf: [24]u8 = undefined;
    const dur = format_duration(&dur_buf, tool.duration_ms, tool.started_ms, row.state, now_ms);
    if (dur.len > 0 and lines.column + dur.len + 2 <= lines.width) {
        try lines.put("  ", .{ .bg = bg }, false);
        try lines.put(dur, dur_style, false);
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

fn draw_codemode_card(
    lines: *Lines,
    app: *const App,
    row: timeline.RowView,
    body: []const u8,
    first: u32,
    count: u32,
    now_ms: i64,
) !void {
    const bg = lines.palette.surface;
    const tool = row.detail.tool;
    const dur_style: Style = .{
        .fg = lines.palette.muted,
        .bg = bg,
        .mods = .{ .dim = true },
    };

    // Collect nested child rows belonging to this codemode call.
    var children: [NESTED_CHILDREN_MAX]u32 = undefined;
    var child_count: usize = 0;
    var verbs: [4][]const u8 = undefined;
    var verb_count: usize = 0;
    const self_index = timeline.RowIndex.of(row.index);
    for (first..count) |idx| {
        if (idx == row.index) continue;
        const candidate = app.chat_timeline().row(@intCast(idx));
        if (candidate.kind != .tool_call or candidate.detail != .tool) continue;
        if (candidate.detail.tool.parent != self_index) continue;
        if (child_count < NESTED_CHILDREN_MAX) {
            children[child_count] = @intCast(idx);
            child_count += 1;
        }
        const vname = if (candidate.tool_verb.len > 0) candidate.tool_verb else candidate.title;
        if (vname.len > 0 and verb_count < verbs.len) {
            var seen = false;
            for (verbs[0..verb_count]) |prev| {
                if (std.mem.eql(u8, prev, vname)) {
                    seen = true;
                    break;
                }
            }
            if (!seen) {
                verbs[verb_count] = vname;
                verb_count += 1;
            }
        }
    }

    // Header: icon + codemode + call count summary + duration.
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
    try lines.put(state_icon(row.state), icon_style, false);
    try lines.put(" ", .{ .bg = bg }, false);
    try lines.put("codemode", verb_style, false);

    const total_calls = if (child_count > 0) child_count else tool.retained;
    if (total_calls > 0) {
        var summary_buf: [128]u8 = undefined;
        var sw: Writer = .fixed(&summary_buf);
        const noun: []const u8 = if (total_calls == 1) "call" else "calls";
        buf_print(&sw, "  {d} {s}", .{ total_calls, noun });
        if (verb_count > 0) {
            buf_write(&sw, " · ");
            for (verbs[0..verb_count], 0..) |v, i| {
                if (i > 0) buf_write(&sw, ", ");
                buf_write(&sw, v);
            }
        }
        try lines.put(sw.buffered(), .{ .fg = lines.palette.muted, .bg = bg }, false);
    }

    var dur_buf: [24]u8 = undefined;
    const dur = format_duration(&dur_buf, tool.duration_ms, tool.started_ms, row.state, now_ms);
    if (dur.len > 0 and lines.column + dur.len + 2 <= lines.width) {
        try lines.put("  ", .{ .bg = bg }, false);
        try lines.put(dur, dur_style, false);
    }
    try lines.fill_row(bg);

    const indent: u16 = if (lines.width > 6) 2 else 0;
    const script = if (row.block.len > 0) row.block else row.subject;
    // Do not repeat a single child's command text when collapsed; Ctrl+O reveals the Lua wrapper.
    const skip_dup_script = blk: {
        if (app.tools_expanded or child_count != 1 or script.len == 0) break :blk false;
        const only = app.chat_timeline().row(children[0]);
        const end = std.mem.findAny(u8, only.subject, "\r\n") orelse only.subject.len;
        const subj = only.subject[0..end];
        break :blk subj.len > 0 and std.mem.find(u8, script, subj) != null;
    };
    if (script.len > 0 and !skip_dup_script) {
        try draw_highlighted_lines(
            lines,
            script,
            row.block_code,
            COLLAPSE_CODEMODE_LINES,
            app.tools_expanded,
            indent,
            lines.palette.text,
        );
    }

    // Nested child calls rendered as a tree under the codemode card.
    var any_child_patch = false;
    for (children[0..child_count], 0..) |c_idx, i| {
        const child = app.chat_timeline().row(c_idx);
        const c_tool = child.detail.tool;
        const is_last = i + 1 == child_count;
        const conn_style: Style = .{ .fg = lines.palette.border_focus, .bg = bg };
        const c_icon_style: Style = .{
            .fg = state_color(lines.palette, child.state),
            .bg = bg,
            .mods = .{ .bold = true },
        };
        if (indent > 0) try lines.put_spaces(indent, .{ .bg = bg });
        try lines.put(if (is_last) "└─ " else "├─ ", conn_style, false);
        try lines.put(state_icon(child.state), c_icon_style, false);
        try lines.put(" ", .{ .bg = bg }, false);
        const c_verb = if (child.tool_verb.len > 0) child.tool_verb else child.title;
        try lines.put(c_verb, .{ .fg = lines.palette.tool, .bg = bg }, false);
        const c_end = std.mem.findAny(u8, child.subject, "\r\n") orelse child.subject.len;
        const c_subj = child.subject[0..c_end];
        if (c_subj.len > 0 and lines.column + 1 < lines.width) {
            try lines.put(" ", .{ .bg = bg }, false);
            try lines.put(c_subj, .{ .fg = lines.palette.text, .bg = bg }, false);
        }
        var c_dur_buf: [24]u8 = undefined;
        const c_dur = format_duration(
            &c_dur_buf,
            c_tool.duration_ms,
            c_tool.started_ms,
            child.state,
            now_ms,
        );
        if (c_dur.len > 0 and lines.column + c_dur.len + 2 <= lines.width) {
            try lines.put("  ", .{ .bg = bg }, false);
            try lines.put(c_dur, dur_style, false);
        }
        try lines.fill_row(bg);

        const child_indent: u16 = @min(indent + 3, lines.width -| 4);
        if (child.patch.len > 0) {
            any_child_patch = true;
            try draw_unified_diff(
                lines,
                child.patch,
                child.patch_code,
                app.tools_expanded,
                child_indent,
            );
        }
        const c_body = markdown.clip_utf8(child.body, BODY_BYTES_MAX);
        if (child.state == .failed and c_body.len > 0) {
            try draw_tail_lines(
                lines,
                c_body,
                COLLAPSE_OUTPUT_LINES,
                app.tools_expanded,
                child_indent,
                lines.palette.danger_text,
            );
        } else if (app.tools_expanded and c_tool.verb == .read and c_body.len > 0) {
            try draw_highlighted_lines(
                lines,
                c_body,
                child.body_code,
                COLLAPSE_OUTPUT_LINES,
                true,
                child_indent,
                lines.palette.text,
            );
        }
    }

    if (!any_child_patch and row.patch.len > 0) {
        try draw_unified_diff(lines, row.patch, row.patch_code, app.tools_expanded, indent);
    }
    if (row.state == .failed and body.len > 0) {
        try draw_head_lines(
            lines,
            body,
            COLLAPSE_OUTPUT_LINES,
            app.tools_expanded,
            indent,
            lines.palette.danger_text,
        );
    }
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
    try lines.put(state_icon(if (failed) .failed else row.state), icon_style, false);
    try lines.put(" ", .{ .bg = bg }, false);
    const cmd_end = std.mem.findAny(u8, row.title, "\r\n") orelse row.title.len;
    try lines.put(row.title[0..cmd_end], cmd_style, false);

    if (cmd.exit) |code| {
        var badge_buf: [24]u8 = undefined;
        const badge = std.mem.print(&badge_buf, "exit {d}", .{code}) catch "";
        if (badge.len > 0 and lines.column + badge.len + 2 <= lines.width) {
            const badge_fg = if (code == 0) lines.palette.success else lines.palette.danger;
            try lines.put("  ", .{ .bg = bg }, false);
            try lines.put(badge, .{ .fg = badge_fg, .bg = bg, .mods = .{ .bold = true } }, false);
        }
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
    if (lines.lines.items.len > 0) try lines.newline();
    const bg = lines.palette.surface;
    const bar_style: Style = .{ .fg = lines.palette.accent, .bg = bg };
    const text_style: Style = .{ .fg = lines.palette.strong, .bg = bg };
    const indent: u16 = if (lines.width > 4) 2 else 0;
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
    try lines.newline();
}

fn draw_agent_block(
    lines: *Lines,
    body: []const u8,
    extra: []const u8,
    body_code: []const timeline.CodeSpan,
) !void {
    const prose_style: Style = .{ .fg = lines.palette.text };
    var content = markdown.Lines.init(body, true);
    for (0..body.len + 1) |_| {
        const line = content.next() orelse break;
        const bytes = content.bytes(line);
        switch (line.kind) {
            .fence => {
                if (content.in_code) {
                    const lang = std.mem.trim(u8, std.mem.trimStart(u8, bytes, " `"), " \t");
                    if (lang.len > 0) {
                        const bg = lines.palette.surface;
                        const lang_style: Style = .{
                            .fg = lines.palette.faint,
                            .bg = bg,
                            .mods = .{ .dim = true },
                        };
                        try lines.put("  ", .{ .bg = bg }, false);
                        try lines.put(lang, lang_style, false);
                        try lines.fill_row(bg);
                    }
                }
            },
            .code => {
                const bg = lines.palette.surface;
                const pad: u16 = @min(2, lines.width -| 2);
                if (pad > 0) try lines.put_spaces(pad, .{ .bg = bg });
                try lines.put_highlighted_slice(
                    bytes,
                    line.start,
                    body_code,
                    bg,
                    lines.palette.text,
                );
                try lines.fill_row(bg);
            },
            .heading => {
                const head = markdown.heading_of(bytes) orelse {
                    const display = try lines.style_text(bytes, prose_style);
                    try lines.put_words(display, 0);
                    try lines.newline();
                    continue;
                };
                const h_style: Style = .{
                    .fg = if (head.level <= 1) lines.palette.accent else lines.palette.strong,
                    .mods = .{ .bold = true },
                };
                const display = try lines.style_text(head.content, h_style);
                try lines.put_words(display, 0);
                try lines.newline();
            },
            .rule => {
                try lines.put_repeat("─", lines.width, .{ .fg = lines.palette.border });
                try lines.newline();
            },
            .list => {
                const item = markdown.list_item_of(bytes) orelse {
                    const display = try lines.style_text(bytes, prose_style);
                    try lines.put_words(display, 0);
                    try lines.newline();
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
            },
            .quote => {
                const q_prefix = "│ ";
                const q_style: Style = .{ .fg = lines.palette.muted, .mods = .{ .italic = true } };
                try lines.put(q_prefix, .{ .fg = lines.palette.muted }, false);
                const hang = @min(lines.column, lines.width -| 1);
                const content_bytes = if (bytes.len >= 2) bytes[2..] else "";
                const display = try lines.style_text(content_bytes, q_style);
                const bar_s: Style = .{ .fg = lines.palette.muted };
                try lines.put_words_styled(display, hang, "│", bar_s, .default);
                try lines.newline();
            },
            .table_head, .table_body => {
                const tcells = markdown.table_cells(bytes);
                const cell_style: Style = if (line.kind == .table_head)
                    .{ .fg = lines.palette.strong, .mods = .{ .bold = true } }
                else
                    prose_style;
                for (tcells.values[0..tcells.count], 0..) |cell, idx| {
                    if (idx > 0) try lines.put(" │ ", .{ .fg = lines.palette.border }, false);
                    const display = try lines.style_text(cell, cell_style);
                    try lines.put_run(display, null);
                }
                try lines.newline();
                if (line.kind == .table_head) {
                    const rule_len = @max(
                        @min(lines.width, @as(u16, tcells.count) * 10),
                        @min(lines.width, 16),
                    );
                    try lines.put_repeat("─", rule_len, .{ .fg = lines.palette.border });
                    try lines.newline();
                }
            },
            .text => {
                if (bytes.len > 0) {
                    const display = try lines.style_text(bytes, prose_style);
                    try lines.put_words(display, 0);
                }
                try lines.newline();
            },
        }
    }
    if (extra.len > 0) {
        const details = markdown.clip_utf8(extra, BODY_BYTES_MAX);
        try lines.put_text(details, false, .{ .fg = lines.palette.danger_text }, 0);
        try lines.newline();
    }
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

fn layout_prompt(lines: *Lines, editor: *const App.Editor) !Position {
    try lines.put("> ", .{ .fg = lines.palette.accent, .mods = .{ .bold = true } }, false);
    var cursor: Position = .{ .x = 0, .y = 0 };
    var offset: usize = 0;
    var parts = std.mem.splitScalar(u8, editor.text(), '\n');
    for (0..editor.len + 1) |index| {
        const part = parts.next() orelse break;
        if (index > 0) try lines.newline();
        if (offset <= editor.cursor and editor.cursor <= offset + part.len) {
            const cut = editor.cursor - offset;
            try lines.put(part[0..cut], lines.s_normal(), true);
            cursor = lines.position();
            if (cursor.x == lines.width) {
                cursor.x = 0;
                cursor.y += 1;
            }
            try lines.put(part[cut..], lines.s_normal(), true);
        } else try lines.put(part, lines.s_normal(), true);
        offset += part.len + 1;
    }
    try lines.newline();
    if (cursor.y == lines.lines.items.len) try lines.newline();
    return cursor;
}

/// The rows of a request's title, reason or message text that a card shows.
const REQUEST_TEXT_ROWS_MAX = 6;
/// The options of a select card shown at one time.
const REQUEST_OPTION_ROWS_MAX = 8;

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
    for (0..REQUEST_TEXT_ROWS_MAX) |_| {
        const part = parts.next() orelse return;
        try lines.put_spaces(2, .{ .bg = bg });
        try put_card_run(lines, part, style);
        try lines.fill_row(bg);
    }
}

/// Text on a card row: a wrapped row starts at column 2, on the card surface.
fn put_card_run(lines: *Lines, bytes: []const u8, style: Style) !void {
    const bg = lines.palette.surface;
    try lines.put_run_with_wrap(.{ .bytes = bytes, .plain = style }, 2, "", style, bg);
}

/// The card of the oldest open request, above the editor. Returns the cursor of an input.
fn layout_request(lines: *Lines, app: *const App, head: *const App.OpenRequest) !?Position {
    const bg = lines.palette.surface;
    const text_style: Style = .{ .fg = lines.palette.text, .bg = bg };
    const dim_style: Style = .{ .fg = lines.palette.muted, .bg = bg, .mods = .{ .dim = true } };
    const form = head.form();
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
    if (head.title.len > 0) {
        const title_style: Style = .{ .fg = lines.palette.strong, .bg = bg, .mods = bold };
        try put_request_text(lines, head.title, title_style);
    }
    if (head.reason.len > 0) try put_request_text(lines, head.reason, text_style);
    if (head.message.len > 0) try put_request_text(lines, head.message, text_style);
    var cursor: ?Position = null;
    const chosen_style: Style = .{
        .fg = lines.palette.strong,
        .bg = lines.palette.selection,
        .mods = .{ .bold = true, .selection = true },
    };
    switch (form) {
        .approval => {
            try lines.put_spaces(2, .{ .bg = bg });
            var decisions = head.decisions.iterator();
            var index: u32 = 0;
            while (decisions.next()) |decision| : (index += 1) {
                if (index > 0) try lines.put("  ", .{ .bg = bg }, false);
                const style = if (index == app.request_choice) chosen_style else text_style;
                try lines.put(approval_label(decision), style, false);
            }
            try lines.fill_row(bg);
        },
        .select => {
            const count = head.choice_count();
            const first = app.request_choice -| (REQUEST_OPTION_ROWS_MAX - 1);
            for (first..@min(count, first + REQUEST_OPTION_ROWS_MAX)) |index| {
                const chosen = index == app.request_choice;
                const style = if (chosen) chosen_style else text_style;
                try lines.put(if (chosen) "> " else "  ", style, false);
                try lines.put(head.options[index], style, false);
                try lines.fill_row(if (chosen) lines.palette.selection else bg);
            }
        },
        .confirm => {
            try lines.put_spaces(2, .{ .bg = bg });
            const yes_style = if (app.request_choice == 0) chosen_style else text_style;
            const no_style = if (app.request_choice == 1) chosen_style else text_style;
            try lines.put("[y] Yes", yes_style, false);
            try lines.put("  ", .{ .bg = bg }, false);
            try lines.put("[n] No", no_style, false);
            try lines.fill_row(bg);
        },
        .input, .editor => {
            const editor = &app.request_editor;
            const accent: Style = .{ .fg = lines.palette.accent, .bg = bg, .mods = bold };
            var offset: usize = 0;
            var parts = std.mem.splitScalar(u8, editor.text(), '\n');
            for (0..editor.len + 1) |index| {
                const part = parts.next() orelse break;
                try lines.put(if (index == 0) "> " else "  ", accent, false);
                if (offset <= editor.cursor and editor.cursor <= offset + part.len) {
                    const cut = editor.cursor - offset;
                    try put_card_run(lines, part[0..cut], text_style);
                    var at_cursor = lines.position();
                    if (at_cursor.x == lines.width) {
                        at_cursor = .{ .x = 2, .y = at_cursor.y + 1 };
                    }
                    cursor = at_cursor;
                    try put_card_run(lines, part[cut..], text_style);
                } else {
                    try put_card_run(lines, part, text_style);
                }
                try lines.fill_row(bg);
                offset += part.len + 1;
            }
        },
    }
    const hint: []const u8 = switch (form) {
        .approval => "Enter: choose  Left/Right: move  Esc: cancel",
        .select => "Up/Down: move  Enter: choose  Esc: cancel",
        .confirm => "Enter: choose  Left/Right: move  Esc: cancel",
        .input => "Enter: send  Esc: cancel",
        .editor => "Alt+Enter: send  Enter: new line  Esc: cancel",
    };
    try lines.put_spaces(2, .{ .bg = bg });
    try lines.put(hint, dim_style, false);
    try lines.fill_row(bg);
    return cursor;
}

/// The clock of a running turn, on the awake clock: the rule shows its activity.
const Running = struct { started_ms: i64, now_ms: i64 };

fn layout_editor_rule(
    lines: *Lines,
    focused: bool,
    running: ?Running,
    overflow_lines: usize,
) !void {
    const border_color = if (focused) lines.palette.border_focus else lines.palette.border;
    const rule_style: Style = .{ .fg = border_color };
    var label_buf: [activity.LABEL_BYTES_MAX]u8 = undefined;
    const label: []const u8 = if (running) |turn|
        activity.label(&label_buf, turn.started_ms, turn.now_ms, overflow_lines)
    else if (overflow_lines > 0)
        std.mem.print(&label_buf, "↑ {d} more", .{overflow_lines}) catch ""
    else
        "";
    const label_style: Style = if (running != null)
        .{ .fg = lines.palette.tool, .mods = .{ .bold = true } }
    else
        .{ .fg = lines.palette.muted, .mods = .{ .dim = true } };
    try lines.put_rule(label, label_style, rule_style, .default);
}

/// The queued prompts the strip shows at most; a count stands for the older ones.
const QUEUE_ROWS_MAX = 3;

/// The strip over the editor: the newest queued prompts with their badge, then the key.
fn layout_queue(lines: *Lines, queue: []const wire.QueueEntry, max_rows: u16) !void {
    assert(queue.len > 0);
    assert(max_rows > 0);
    const hint_rows: u16 = @intFromBool(max_rows > 1);
    const shown = @min(queue.len, QUEUE_ROWS_MAX, max_rows - hint_rows);
    const older = queue.len - shown;
    for (queue[older..]) |entry| {
        const badge: []const u8, const color = switch (entry.mode) {
            .steer => .{ "[steer] ", lines.palette.tool },
            .queue => .{ "[follow-up] ", lines.palette.accent },
        };
        try lines.put("  ", .{}, false);
        try lines.put(badge, .{ .fg = color, .mods = .{ .bold = true } }, false);
        const first_line = std.mem.cutScalar(u8, entry.text, '\n');
        const shown_text = if (first_line) |cut| cut[0] else entry.text;
        try lines.put(shown_text, lines.s_normal(), false);
        try lines.newline();
    }
    if (hint_rows == 0) return;
    var buffer: [64]u8 = undefined;
    const hint = if (older > 0)
        std.mem.print(&buffer, "  {d} more · Alt+Up: edit the last one", .{older}) catch ""
    else
        "  Alt+Up: edit the last one";
    try lines.put(hint, lines.s_dim(), false);
    try lines.newline();
}

fn layout_settings(lines: *Lines, app: *const App, setting: App.Setting, height: u16) !void {
    const label: []const u8 = switch (setting) {
        .model => "Model",
        .effort => "Effort",
        .mode => "Access mode",
    };
    try lines.put("Settings / ", lines.s_bold(), false);
    try lines.put(label, lines.s_bold(), false);
    try lines.newline();
    try lines.put("Tab: field  Up/Down: choice  Enter: apply  Esc: close", lines.s_dim(), false);
    try lines.newline();
    const count = app.choice_count(setting);
    if (count == 0) {
        try lines.put("No choices", lines.s_dim(), false);
        try lines.newline();
        return;
    }
    const page = height -| 2;
    const first = app.choice -| (page -| 1);
    for (first..@min(count, first + page)) |index| {
        var buffer: [256]u8 = undefined;
        const chosen = index == app.choice;
        const style: Style = if (chosen) lines.s_bold() else lines.s_normal();
        try lines.put(if (chosen) "> " else "  ", style, false);
        try lines.put(app.choice_value(&buffer, setting, @intCast(index)), style, false);
        try lines.newline();
    }
}

fn layout_model_picker(lines: *Lines, app: *App, height: u16) !void {
    const picker = &app.model_picker;
    try lines.put("Models", lines.s_bold(), false);
    if (picker.filter().len > 0) {
        try lines.put("  /", lines.s_dim(), false);
        try lines.put(picker.filter(), lines.s_normal(), false);
    }
    try lines.newline();
    try lines.put("Type to filter  Enter: select  Esc: close", lines.s_dim(), false);
    try lines.newline();

    const page = height -| 2;
    app.page_rows = @max(1, page);
    const count = picker.visible_count();
    if (count == 0) {
        const empty_msg = if (picker.filter().len > 0) "No matching models" else "No models";
        try lines.put(empty_msg, lines.s_dim(), false);
        try lines.newline();
        return;
    }
    const first = picker.selected -| (page -| 1);
    const current = app.status.model();
    for (first..@min(count, first + page)) |index| {
        const model = picker.visible_model(app.models, @intCast(index)) orelse continue;
        const chosen = index == picker.selected;
        const style: Style = if (chosen) lines.s_bold() else lines.s_normal();
        const meta_style: Style = if (chosen) lines.s_bold() else lines.s_dim();
        var full_buf: [256]u8 = undefined;
        const full = std.mem.print(
            &full_buf,
            "{s}/{s}",
            .{ model.provider, model.id },
        ) catch model.id;
        try lines.put(if (chosen) "> " else "  ", style, false);
        try lines.put(full, style, false);
        if (std.mem.eql(u8, full, current)) {
            try lines.put(" *", .{ .fg = lines.palette.accent }, false);
        }
        if (model.name.len > 0 and !std.mem.eql(u8, model.name, model.id)) {
            try lines.put("  ", meta_style, false);
            try lines.put(model.name, meta_style, false);
        }
        try lines.newline();
    }
}

fn layout_fork_picker(lines: *Lines, app: *App, height: u16) !void {
    const picker = &app.fork_picker;
    try lines.put("Fork from message", lines.s_bold(), false);
    try lines.newline();
    try lines.put(
        "Enter: fork before message  j/k or Up/Down: move  Esc: close",
        lines.s_dim(),
        false,
    );
    try lines.newline();

    const page = height -| 2;
    app.page_rows = @max(1, page);
    const count: u32 = @intCast(picker.entries.items.len);
    if (count == 0) {
        try lines.put("No user messages", lines.s_dim(), false);
        try lines.newline();
        return;
    }
    const first = picker.selected -| (page -| 1);
    for (first..@min(count, first + page)) |index| {
        const entry = picker.entries.items[index];
        const chosen = index == picker.selected;
        const style: Style = if (chosen) lines.s_bold() else lines.s_normal();
        const meta_style: Style = if (chosen) lines.s_bold() else lines.s_dim();
        var idx_buf: [24]u8 = undefined;
        const label = std.mem.print(&idx_buf, "#{d} ", .{entry.turn_index}) catch "# ";
        try lines.put(if (chosen) "> " else "  ", style, false);
        try lines.put(label, meta_style, false);
        // Show first line preview of the user message.
        const first_line = if (std.mem.findScalar(u8, entry.text, '\n')) |nl|
            entry.text[0..nl]
        else
            entry.text;
        try lines.put(first_line, style, false);
        try lines.newline();
    }
}

fn put_right_aligned(lines: *Lines, text: []const u8, width: u16, style: Style) !void {
    const used = lines.measure(text);
    if (used < width) {
        const pad = width - used;
        try lines.put_spaces(pad, .{ .bg = style.bg });
    }
    try lines.put(text, style, false);
}

fn layout_resume(lines: *Lines, app: *App, height: u16, now_s: i64) !void {
    const picker = &app.resume_picker;
    try lines.put("Sessions", lines.s_bold(), false);
    if (picker.filter().len > 0) {
        try lines.put("  /", lines.s_dim(), false);
        try lines.put(picker.filter(), lines.s_normal(), false);
    }
    try lines.newline();

    switch (picker.mode) {
        .browse => {
            const hint = if (app.session_len == 0)
                "Enter: open  n: new  Ctrl+R: rename  Ctrl+D: trash  Esc: quit"
            else
                "Enter: open  Ctrl+R: rename  Ctrl+D: trash  Esc: close";
            try lines.put(hint, lines.s_dim(), false);
        },
        .rename => {
            try lines.put("Rename: ", lines.s_bold(), false);
            try lines.put(picker.rename_text(), lines.s_normal(), false);
            try lines.put("  (Enter: save, Esc: cancel)", lines.s_dim(), false);
        },
        .confirm_trash => {
            const target = if (picker.selected_entry()) |entry| entry.display_title() else "";
            try lines.put("Trash \"", lines.s_bold(), false);
            try lines.put(target, lines.s_bold(), false);
            try lines.put("\"? (y/n)", lines.s_bold(), false);
        },
    }
    try lines.newline();

    const notice_rows: u16 = @intFromBool(app.notice().len > 0);
    const page = height -| (2 + notice_rows);
    app.page_rows = @max(1, page);
    const count = picker.visible_count();
    if (count == 0) {
        const empty_msg = if (picker.filter().len > 0) "No matching sessions" else "No sessions";
        try lines.put(empty_msg, lines.s_dim(), false);
        try lines.newline();
    } else if (page > 0) {
        const first = picker.selected -| (page -| 1);
        const full_width = lines.width;
        const age_col: u16 = 10;
        const size_col: u16 = 8;
        const right_width: u16 = 3 + age_col + 3 + size_col;
        const aligned = full_width > right_width + 8;

        for (first..@min(count, first + page)) |index| {
            const entry = picker.visible_entry(@intCast(index)) orelse continue;
            const chosen = index == picker.selected;
            const style: Style = if (chosen) lines.s_bold() else lines.s_normal();
            const meta_style: Style = if (chosen) lines.s_bold() else lines.s_dim();
            var age_buf: [16]u8 = undefined;
            var size_buf: [16]u8 = undefined;
            const age = popup.format_age(entry.last_active, now_s, &age_buf);
            const size = popup.format_size(entry.size_bytes, entry.events, &size_buf);

            if (aligned) {
                const left_width = full_width - right_width;
                lines.width = left_width;
                try lines.put(if (chosen) "> " else "  ", style, false);
                if (entry.status == .running) {
                    try lines.put("● ", style, false);
                } else if (entry.held_outside) {
                    try lines.put("lock ", meta_style, false);
                }
                try lines.put(entry.display_title(), style, false);
                if (lines.column < left_width) {
                    try lines.put_spaces(left_width - lines.column, .{});
                }
                lines.width = full_width;
                try lines.put(" | ", lines.s_dim(), false);
                try put_right_aligned(lines, age, age_col, meta_style);
                try lines.put(" | ", lines.s_dim(), false);
                try put_right_aligned(lines, size, size_col, meta_style);
            } else {
                try lines.put(if (chosen) "> " else "  ", style, false);
                if (entry.status == .running) {
                    try lines.put("● ", style, false);
                } else if (entry.held_outside) {
                    try lines.put("lock ", meta_style, false);
                }
                try lines.put(entry.display_title(), style, false);
                try lines.put(" | ", lines.s_dim(), false);
                try lines.put(age, meta_style, false);
                try lines.put(" | ", lines.s_dim(), false);
                try lines.put(size, meta_style, false);
            }
            try lines.newline();
        }
    }
    if (app.notice().len > 0) {
        try lines.put(app.notice(), lines.s_dim(), false);
        try lines.newline();
    }
}

fn layout_command_popup(
    lines: *Lines,
    cmd: *popup.CommandPopup,
    max_rows: u16,
) !void {
    if (max_rows == 0) return;
    const bg = lines.palette.surface;
    const total = cmd.match_count();
    const dim_bg: Style = .{ .fg = lines.palette.muted, .bg = bg, .mods = .{ .dim = true } };
    if (total == 0) {
        const none: []const u8 = switch (cmd.listing) {
            .commands, .mode_values, .theme_values => "  No matching commands",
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
        const entry = cmd.matched_entry(@intCast(idx)) orelse continue;
        const chosen = idx == cmd.selected;
        const row_bg = if (chosen) lines.palette.selection else bg;
        const chosen_style: Style = .{
            .fg = lines.palette.strong,
            .bg = row_bg,
            .mods = .{ .bold = true, .selection = true },
        };
        const name_style: Style = if (chosen)
            chosen_style
        else
            .{ .fg = lines.palette.text, .bg = row_bg };
        const desc_style: Style = if (chosen)
            chosen_style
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
    const page: u16 = height -| 2;
    app.page_rows = @max(1, page);
    const total = popup.HelpOverlay.total_lines();
    const max_scroll = total -| app.page_rows;
    if (app.help_overlay.scroll > max_scroll) app.help_overlay.scroll = max_scroll;
    const first = app.help_overlay.scroll;
    const last = @min(total, first + page);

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
    try lines.put("Up/Down/PgUp/PgDn: scroll  Esc or q: close", lines.s_dim(), false);
    try lines.newline();

    if (page == 0) return;

    const key_col: u16 = @min(26, @max(12, lines.width / 2));
    var line_idx: u32 = 0;
    const groups = std.enums.values(popup.HelpOverlay.Group);
    for (groups, 0..) |group, g_idx| {
        if (g_idx > 0) {
            if (line_idx >= first and line_idx < last) try lines.newline();
            line_idx += 1;
        }
        if (line_idx >= first and line_idx < last) {
            try lines.put(group.title(), lines.s_bold(), false);
            try lines.newline();
        }
        line_idx += 1;
        for (popup.HelpOverlay.BINDINGS) |binding| {
            if (binding.group != group) continue;
            if (line_idx >= first and line_idx < last) {
                try lines.put("  ", lines.s_normal(), false);
                try lines.put(binding.keys, lines.s_bold(), false);
                if (lines.column + 2 < lines.width) {
                    const target = @min(2 + key_col, lines.width -| 1);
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

/// Column where each field of a subagent row starts.
const SUBAGENT_WHO_COLUMN = 18;
const SUBAGENT_STATE_COLUMN = 46;
const SUBAGENT_ELAPSED_COLUMN = 56;
const SUBAGENT_COST_COLUMN = 64;

fn layout_subagents(lines: *Lines, app: *const App, height: u16, now_ms: i64) !void {
    const drawer = &app.subagents;
    var title_buffer: [32]u8 = undefined;
    const title =
        std.mem.print(&title_buffer, "Subagents ({d})", .{drawer.count}) catch "Subagents";
    try lines.put(title, lines.s_bold(), false);
    try lines.newline();
    try lines.put("Up/Down: move  Enter: transcript  Esc: close", lines.s_dim(), false);
    try lines.newline();
    const page: u32 = height -| 3;
    if (drawer.count == 0) {
        try lines.put("No subagents in this session.", lines.s_dim(), false);
        try lines.newline();
    }
    const first: u32 = if (drawer.choice >= page) drawer.choice + 1 - page else 0;
    const end: u32 = @min(drawer.count, first + page);
    for (drawer.list()[first..end], first..) |*entry, index| {
        const selected = index == drawer.choice;
        const name_style = if (selected) lines.s_bold() else lines.s_normal();
        try lines.put(if (selected) "▸ " else "  ", .{ .fg = lines.palette.accent }, false);
        try put_clipped(lines, entry.name(), name_style, SUBAGENT_WHO_COLUMN - 1);
        try pad_to(lines, SUBAGENT_WHO_COLUMN);
        const who_style = lines.s_normal();
        if (entry.role().len > 0) {
            try put_clipped(lines, entry.role(), who_style, SUBAGENT_STATE_COLUMN - 1);
            if (entry.model().len > 0) {
                try put_clipped(lines, " · ", who_style, SUBAGENT_STATE_COLUMN - 1);
            }
        }
        try put_clipped(lines, entry.model(), who_style, SUBAGENT_STATE_COLUMN - 1);
        try pad_to(lines, SUBAGENT_STATE_COLUMN);
        try put_clipped(
            lines,
            if (entry.state) |state| @tagName(state) else "unknown",
            .{ .fg = subagent_state_color(lines.palette, entry.state) },
            SUBAGENT_ELAPSED_COLUMN - 1,
        );
        try pad_to(lines, SUBAGENT_ELAPSED_COLUMN);
        var elapsed_buffer: [24]u8 = undefined;
        try lines.put(subagent_elapsed(&elapsed_buffer, entry, now_ms), lines.s_dim(), false);
        if (entry.cost) |cost| {
            try pad_to(lines, SUBAGENT_COST_COLUMN);
            var cost_buffer: [32]u8 = undefined;
            const text = std.mem.print(&cost_buffer, "${d:.2}", .{cost}) catch "$?";
            try lines.put(text, lines.s_normal(), false);
        }
        try lines.newline();
    }
    if (drawer.left_out > 0) {
        var more_buffer: [48]u8 = undefined;
        const more =
            std.mem.print(&more_buffer, "… {d} more not shown", .{drawer.left_out}) catch "";
        try lines.put(more, lines.s_dim(), false);
        try lines.newline();
    }
    if (app.notice().len > 0) {
        try lines.put(app.notice(), lines.s_dim(), false);
        try lines.newline();
    }
}

fn layout_transcript_head(lines: *Lines, app: *const App) !void {
    const drawer = &app.subagents;
    assert(drawer.view == .transcript);
    assert(drawer.shown < drawer.count);
    try lines.put("Transcript · ", lines.s_bold(), false);
    try lines.put(drawer.list()[drawer.shown].name(), lines.s_bold(), false);
    try lines.put(" · read-only", lines.s_dim(), false);
    try lines.newline();
    try lines.put("PgUp/PgDn: scroll  Esc: back", lines.s_dim(), false);
    try lines.newline();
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

const UsageError = std.mem.Allocator.Error || Writer.Error;

fn layout_usage(lines: *Lines, usage: *const ProviderUsage) UsageError!void {
    var buffer: [ProviderUsage.TEXT_BYTES_MAX]u8 = undefined;
    try usage_line(lines, usage.title(&buffer), lines.s_bold());
    try usage_line(lines, "Esc: close", lines.s_dim());
    if (usage.age(&buffer)) |text| try usage_line(lines, text, lines.s_dim());
    if (usage.notice(&buffer)) |text| try usage_line(lines, text, lines.s_dim());
    if (usage.website()) |url| try usage_line(lines, url, lines.s_normal());
    if (usage.snapshot) |*snapshot| {
        for (snapshot.rows()) |*row| {
            try usage_line(lines, ProviderUsage.row_title(row), lines.s_bold());
            try usage_line(lines, ProviderUsage.detail(row, &buffer), lines.s_normal());
            if (usage.pace(row)) |text| try usage_line(lines, text, lines.s_dim());
            if (usage.reset(row, &buffer)) |text| try usage_line(lines, text, lines.s_dim());
        }
    }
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

fn footer_two_line(lines: *Lines, app: *const App) !void {
    const bg = lines.palette.surface;
    const stats = &app.status;
    const full_width = lines.width;

    // Footer Line 1: ~/path/to/cwd (branch) · title and right-aligned chips.
    var cwd_buf: [1024]u8 = undefined;
    const cwd_raw = app.cwd_display(&cwd_buf);
    const branch_text = app.branch();
    const title_text = if (app.title_len > 0) app.title() else "";
    const mode_text = app.setting_value(.mode);
    const is_full_mode = app.is_full_mode();

    // Measure right-hand chips so cwd + branch + title never overwrite them.
    var chips_buf: [128]u8 = undefined;
    var cw: Writer = .fixed(&chips_buf);
    buf_write(&cw, mode_text);
    if (app.busy) buf_write(&cw, "  running");
    const chips_width = lines.measure(cw.buffered());
    const left_cap: u16 = if (full_width > chips_width + 4)
        full_width - chips_width - 2
    else
        full_width;

    const branch_w: u16 = if (branch_text.len > 0) lines.measure(branch_text) + 3 else 0;
    const title_w: u16 = if (title_text.len > 0)
        @min(lines.measure(title_text) + 3, left_cap / 2)
    else
        0;
    const cwd_budget: u16 = @max(left_cap -| branch_w -| title_w, @min(left_cap, 12));
    var clipped_cwd_buf: [1024]u8 = undefined;
    const cwd_text = clip_path_start(cwd_raw, cwd_budget, &clipped_cwd_buf);

    lines.width = left_cap;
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

    if (full_width > chips_width + 2) {
        const target = full_width - chips_width;
        if (lines.column < target) {
            try lines.put_spaces(target - lines.column, .{ .bg = bg });
        }
        try lines.put(mode_text, .{
            .fg = if (is_full_mode) lines.palette.warning else lines.palette.muted,
            .bg = bg,
            .mods = .{ .bold = is_full_mode },
        }, false);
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

    if (stats.usage.snapshot) |*snapshot| {
        if (snapshot.count > 0) {
            var u_buf: [ProviderUsage.TEXT_BYTES_MAX]u8 = undefined;
            const compact = stats.usage.compact(&snapshot.rows()[0], &u_buf);
            const u_style: Style = if (snapshot.state == .stale)
                .{ .fg = lines.palette.muted, .bg = bg, .mods = .{ .dim = true } }
            else
                .{ .fg = lines.palette.text, .bg = bg };
            if (need_sep) try lines.put(sep, .{ .bg = bg }, false);
            if (compact.label.len > 0) {
                try lines.put(compact.label, u_style, false);
                try lines.put(" ", u_style, false);
            }
            try lines.put(compact.value, u_style, false);
            need_sep = true;
        }
    }

    // Right-hand side: (provider) model · effort.
    var right_buf: [160]u8 = undefined;
    var rw: Writer = .fixed(&right_buf);
    const provider = app.provider_name();
    const model = stats.model_chip_name();
    const effort = app.setting_value(.effort);
    if (provider.len > 0) buf_print(&rw, "({s}) ", .{provider});
    buf_write(&rw, if (model.len > 0) model else "model ?");
    buf_print(&rw, " · {s}", .{effort});
    const right_text = rw.buffered();
    const right_w = lines.measure(right_text);
    if (lines.column + right_w + 2 <= full_width) {
        try lines.put_spaces(full_width - right_w - lines.column, .{ .bg = bg });
        try lines.put(right_text, .{ .fg = lines.palette.muted, .bg = bg }, false);
    }
    try lines.fill_row(bg);
}

fn at(terminal: *tty.Tty, row: u16, column: u16) tty.Error!void {
    var buffer: [24]u8 = undefined;
    const sequence = std.mem.print(&buffer, "\x1b[{d};{d}H", .{ row + 1, column + 1 }) catch
        unreachable;
    try terminal.write(sequence);
}

fn spool(
    screen: *Screen,
    terminal: *tty.Tty,
    chat: *const Lines,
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
    if (front.cols == 0 or front.rows == 0) return;
    back.clear();
    const width = front.cols;
    const height = front.rows;
    const pal = theme.palette(app.theme_preset);
    var chat = Lines.init(arena, width - 1, method, depth, pal);
    var prompt = Lines.init(arena, width, method, depth, pal);
    var status = Lines.init(arena, width, method, depth, pal);
    const workflow_available = app.workflow_text().len > 0;
    if (workflow_available) {
        const wf_s: Style = .{ .fg = pal.muted, .bg = pal.surface, .mods = .{ .dim = true } };
        try status.put(app.workflow_text(), wf_s, false);
        try status.fill_row(pal.surface);
    }
    try footer_two_line(&status, app);
    const cursor = try layout_prompt(&prompt, &app.editor);
    const wanted_status: u16 = 2 + @as(u16, @intFromBool(workflow_available));
    const status_rows: u16 = if (height > wanted_status) wanted_status else 1;
    const text_rows = height - status_rows;
    const prompt_rows: u16 = @intCast(@min(prompt.lines.items.len, PROMPT_ROWS_MAX, text_rows));
    const prompt_start = @min(cursor.y -| (prompt_rows -| 1), prompt.lines.items.len - prompt_rows);
    const hint_rows: u16 = @intFromBool(text_rows > prompt_rows);
    const frame_rows: u16 = if (text_rows >= prompt_rows + hint_rows + 2) 2 else 0;
    const top_rule_rows: u16 = frame_rows / 2;
    const area_above_prompt = text_rows - prompt_rows - hint_rows - frame_rows;
    var cmd_lines = Lines.init(arena, width, method, depth, pal);
    var popup_rows: u16 = 0;
    const overlay_open = app.setting != null or app.status.usage.shown or
        app.resume_picker.open or app.model_picker.open or app.fork_picker.open or
        app.help_overlay.open or app.subagents.open;
    const card = if (overlay_open) null else app.open_request();
    var card_cursor: ?Position = null;
    if (card) |head| {
        if (area_above_prompt > 0) {
            card_cursor = try layout_request(&cmd_lines, app, head);
            popup_rows = @intCast(@min(cmd_lines.lines.items.len, area_above_prompt));
        }
    } else if (app.command_popup.open and area_above_prompt > 0 and !overlay_open) {
        try layout_command_popup(&cmd_lines, &app.command_popup, area_above_prompt);
        popup_rows = @intCast(@min(cmd_lines.lines.items.len, area_above_prompt));
    } else if (app.queue.len > 0 and area_above_prompt > 0 and !overlay_open) {
        try layout_queue(&cmd_lines, app.queue, area_above_prompt);
        popup_rows = @intCast(@min(cmd_lines.lines.items.len, area_above_prompt));
    }
    const chat_rows = area_above_prompt - popup_rows;
    const frame_top_row = chat_rows + popup_rows;
    const prompt_row = frame_top_row + top_rule_rows;
    const frame_bottom_row = prompt_row + prompt_rows;
    const hint_row = frame_bottom_row + top_rule_rows;
    app.page_rows = @max(1, chat_rows);

    try terminal.write(SYNC_START);
    if (screen.session_serial != app.session_serial) {
        screen.session_serial = app.session_serial;
        screen.exported = null;
    }
    if (app.status.usage.shown) {
        chat.width = width;
        try layout_usage(&chat, &app.status.usage);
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
                const body_rows = text_rows - head_rows;
                app.page_rows = @max(1, body_rows);
                const drawer = &app.subagents;
                const wanted: u32 = body_rows + @as(u32, drawer.scroll) + VIEW_MARGIN_LINES;
                _ = try layout_chat(screen, &chat, app, now_s, wanted, .off);
                const count = chat.lines.items.len;
                drawer.scroll = @intCast(@min(drawer.scroll, count -| body_rows));
                const end = count - drawer.scroll;
                paint_lines(back, &chat, end -| body_rows, end, head_rows);
            },
        }
    } else if (app.resume_picker.open) {
        chat.width = width;
        try layout_resume(&chat, app, text_rows, now_s);
        paint_lines(back, &chat, 0, @min(chat.lines.items.len, text_rows), 0);
    } else if (app.model_picker.open) {
        chat.width = width;
        try layout_model_picker(&chat, app, text_rows);
        paint_lines(back, &chat, 0, @min(chat.lines.items.len, text_rows), 0);
    } else if (app.fork_picker.open) {
        chat.width = width;
        try layout_fork_picker(&chat, app, text_rows);
        paint_lines(back, &chat, 0, @min(chat.lines.items.len, text_rows), 0);
    } else if (app.setting) |setting| {
        try layout_settings(&chat, app, setting, text_rows);
        if (app.notice().len > 0) {
            try chat.put(app.notice(), chat.s_dim(), false);
            try chat.newline();
        }
        paint_lines(back, &chat, 0, @min(chat.lines.items.len, text_rows), 0);
    } else {
        const spool_from: Spool = if (popup_rows > 0)
            .off
        else if (screen.exported) |key|
            .{ .after = key }
        else
            .all;
        const wanted: u32 = chat_rows + @as(u32, @intCast(app.page_offset)) + VIEW_MARGIN_LINES;
        const stable_end = try layout_chat(screen, &chat, app, now_s, wanted, spool_from);
        const count = chat.lines.items.len;
        if (popup_rows == 0) {
            const tail_start = count -| area_above_prompt;
            const spooled = try screen.spool(terminal, &chat, height, tail_start, stable_end);
            // Each spooled line scrolled the terminal up by one row.
            front.scroll_up(spooled);
        }
        const tail_start = count -| chat_rows;
        app.page_offset = @intCast(@min(app.page_offset, tail_start));
        const end = count - app.page_offset;
        paint_lines(back, &chat, end -| chat_rows, end, 0);
        if (popup_rows > 0) {
            paint_lines(back, &cmd_lines, 0, popup_rows, chat_rows);
        }
        if (frame_rows == 2) {
            const focused = !app.command_popup.open and card == null;
            const overflow = prompt.lines.items.len -| PROMPT_ROWS_MAX;
            var top_rule = Lines.init(arena, width, method, depth, pal);
            const running: ?Running = if (app.turn_started_ms) |started_ms|
                .{ .started_ms = started_ms, .now_ms = awake_ms }
            else
                null;
            try layout_editor_rule(&top_rule, focused, running, overflow);
            paint_lines(back, &top_rule, 0, 1, frame_top_row);
            var bottom_rule = Lines.init(arena, width, method, depth, pal);
            try layout_editor_rule(&bottom_rule, focused, null, 0);
            paint_lines(back, &bottom_rule, 0, 1, frame_bottom_row);
        }
        paint_lines(back, &prompt, prompt_start, prompt_start + prompt_rows, prompt_row);
        if (hint_rows > 0) {
            var hint = Lines.init(arena, width, method, depth, pal);
            try hint.put(KEY_HINT_LINE, hint.s_dim(), false);
            try hint.newline();
            paint_lines(back, &hint, 0, 1, hint_row);
        }
    }
    paint_lines(back, &status, 0, status_rows, text_rows);
    if (clear) front.clear();
    var out: Writer.Allocating = .init(arena);
    _ = try diff.diff(front, back, &out.writer, .{
        .depth = depth,
        .method = method,
        .clear = clear,
        .sync = false,
    });
    try terminal.write(out.written());
    std.mem.swap(cells.Buffer, front, back);
    const show_cursor = !overlay_open and card == null and prompt_rows > 0;
    if (card_cursor) |position| {
        if (position.y < popup_rows) {
            try at(terminal, @intCast(chat_rows + position.y), position.x);
            try terminal.write("\x1b[?25h");
        }
    } else if (show_cursor) {
        try at(terminal, @intCast(prompt_row + cursor.y - prompt_start), cursor.x);
        try terminal.write("\x1b[?25h");
    }
    try terminal.write(SYNC_END);
    try terminal.flush();
}

/// Puts the lines `first` to `end` in `back` from `row` down; rows past the screen clip.
fn paint_lines(back: *cells.Buffer, lines: *const Lines, first: usize, end: usize, row: u16) void {
    for (first..end, 0..) |index, offset| {
        const y: i32 = @as(i32, row) + @as(i32, @intCast(offset));
        const cells_first = if (index > 0) lines.lines.items[index - 1].cells_end else 0;
        const line_cells = lines.cells.items[cells_first..lines.lines.items[index].cells_end];
        for (line_cells) |cell| {
            var style = cell.style;
            style.link = back.add_link(cell.link);
            if (cell.text_len == 0) {
                back.put(cell.x, y, .blank, 1, style);
                continue;
            }
            const bytes = lines.cell_text.items[cell.text_start..][0..cell.text_len];
            if (bytes.len == 1 and bytes[0] >= 0x20 and bytes[0] < 0x7f) {
                back.put(cell.x, y, .codepoint(bytes[0]), 1, style);
                continue;
            }
            var segmenter: cells.Segmenter = .{ .text = bytes, .method = lines.method };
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
