//! Lay out the chat in terminal cells. Write displaced chat lines to the primary scrollback.
const std = @import("std");
const client_file = @import("ymir_client");
const markdown = client_file.markdown;
const timeline = client_file.timeline;
const ProviderUsage = client_file.ProviderUsage;
const App = @import("app.zig");
const popup = @import("popup.zig");
const cells = @import("cells.zig");
const diff = @import("diff.zig");
const theme = @import("theme.zig");
const tty = @import("tty.zig");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Color = cells.Color;
const Style = cells.Style;
const Screen = @This();

const BODY_BYTES_MAX = 64 << 10;
const CHAT_BYTES_MAX = 2 << 20;
const CHAT_ITEMS_MAX = 4096;
const SCROLLBACK_LINES_MAX = 2048;
const PROMPT_ROWS_MAX = 8;
pub const KEY_HINT_LINE =
    "/ commands · ? help · Ctrl+O tools · Ctrl+L model · Ctrl+S subagents · F3 usage";
const CLEAR = "\x1b[0m\x1b[2J";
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
const Line = struct { end: u32, key: Key };

const StyledText = struct {
    bytes: []const u8,
    plain: Style,
    styles: []const Style = &.{},

    fn slice(text: StyledText, start: usize, end: usize) StyledText {
        return .{
            .bytes = text.bytes[start..end],
            .plain = text.plain,
            .styles = if (text.styles.len == 0) &.{} else text.styles[start..end],
        };
    }
};

const Lines = struct {
    output: Writer.Allocating,
    lines: std.ArrayList(Line) = .empty,
    text_bytes: std.ArrayList(u8) = .empty,
    text_styles: std.ArrayList(Style) = .empty,
    method: cells.WidthMethod,
    depth: diff.Depth,
    palette: theme.Palette,
    style: Style = .{},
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

    fn newline(lines: *Lines) !void {
        const w = &lines.output.writer;
        if (!lines.style.eql(.{})) {
            try w.writeAll(RESET);
            lines.style = .{};
        }
        try lines.lines.append(lines.output.allocator, .{
            .end = @intCast(w.end),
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
        lines.column += limit;
    }

    fn put_repeat(lines: *Lines, glyph: []const u8, count: u16, style: Style) !void {
        const limit = @min(count, lines.width -| lines.column);
        if (limit == 0) return;
        try lines.apply_style(style);
        for (0..limit) |_| try lines.output.writer.writeAll(glyph);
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
        var segmenter: cells.Segmenter = .{ .text = text.bytes, .method = lines.method };
        for (0..text.bytes.len) |_| {
            const offset = segmenter.position;
            const grapheme = segmenter.next() orelse break;
            if (grapheme.width > lines.width - (indent orelse 0)) {
                if (indent == null) break;
                continue;
            }
            if (lines.column + grapheme.width > lines.width) {
                try lines.text_newline(indent orelse break);
            }
            const style = if (text.styles.len == 0) text.plain else text.styles[offset];
            try lines.put_grapheme(&grapheme, style);
        }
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
        lines.column += grapheme.width;
    }

    fn text_newline(lines: *Lines, indent: u16) !void {
        try lines.newline();
        try lines.output.writer.splatByteAll(' ', indent);
        lines.column = indent;
    }

    fn measure(lines: *const Lines, text: []const u8) u16 {
        var segmenter: cells.Segmenter = .{ .text = text, .method = lines.method };
        var width: u16 = 0;
        for (0..text.len) |_| {
            const grapheme = segmenter.next() orelse break;
            width += grapheme.width;
            if (width > lines.width) break;
        }
        return width;
    }

    fn put_words(lines: *Lines, text: StyledText, indent: u16) !void {
        std.debug.assert(indent <= lines.width);
        std.debug.assert(text.styles.len == 0 or text.styles.len == text.bytes.len);
        var end: usize = 0;
        for (0..text.bytes.len) |_| {
            const rest = text.bytes[end..];
            const word = std.mem.trimStart(u8, rest, " \t");
            if (word.len == 0) break;
            const start = text.bytes.len - word.len;
            const stop = start + (std.mem.findAny(u8, word, " \t") orelse word.len);
            const word_width = lines.measure(text.bytes[start..stop]);
            const spaces_width = lines.measure(text.bytes[end..start]);
            if (spaces_width + word_width > lines.width - lines.column) {
                if (lines.column > indent) try lines.text_newline(indent);
            } else {
                try lines.put_run(text.slice(end, start), null);
            }
            try lines.put_run(text.slice(start, stop), indent);
            end = stop;
        }
    }

    fn style_text(lines: *Lines, bytes: []const u8, plain: Style) !StyledText {
        const arena = lines.output.allocator;
        lines.text_bytes.clearRetainingCapacity();
        lines.text_styles.clearRetainingCapacity();
        var parts = markdown.Inline.init(bytes);
        for (0..bytes.len) |_| {
            const part = parts.next() orelse break;
            const style: Style = switch (part.kind) {
                .bold => .{ .fg = lines.palette.strong, .bg = plain.bg, .mods = .{ .bold = true } },
                .italic => .{ .fg = plain.fg, .bg = plain.bg, .mods = .{ .italic = true } },
                .strike => .{ .fg = lines.palette.muted, .bg = plain.bg, .mods = .{ .strike = true } },
                .code => .{ .fg = lines.palette.inline_code, .bg = plain.bg },
                .link => .{ .fg = lines.palette.accent, .bg = plain.bg, .mods = .{ .underline = .single } },
                .path => .{ .fg = lines.palette.accent, .bg = plain.bg },
                .text => plain,
            };
            const span = parts.bytes(part);
            try lines.text_bytes.appendSlice(arena, span);
            try lines.text_styles.appendNTimes(arena, style, span.len);
        }
        return .{
            .bytes = lines.text_bytes.items,
            .plain = plain,
            .styles = lines.text_styles.items,
        };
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
            if (line.kind == .code) {
                const code_style = lines.s_code();
                const padding = @min(2, lines.width -| (indent + 2));
                if (padding > 0) try lines.put("  "[0..padding], code_style, false);
                try lines.put_words(.{ .bytes = bytes, .plain = code_style }, indent + padding);
            } else {
                const display = if (styled)
                    try lines.style_text(bytes, plain)
                else
                    StyledText{ .bytes = bytes, .plain = plain };
                try lines.put_words(display, indent);
            }
        }
    }
};

exported: ?Key = null,
session_serial: u32 = 0,

fn row_bytes(row: timeline.RowView) usize {
    return @min(row.body.len, BODY_BYTES_MAX) + @min(row.extra.len, BODY_BYTES_MAX) + 512;
}

fn layout_chat(lines: *Lines, app: *const App) !u32 {
    const count = app.timeline.row_count();
    var first = count;
    var bytes: usize = 0;
    for (0..@min(count, CHAT_ITEMS_MAX)) |_| {
        bytes += row_bytes(app.timeline.row(first - 1));
        if (bytes > CHAT_BYTES_MAX) break;
        first -= 1;
    }
    var stable_end = count;
    for (first..count) |index| {
        const row = app.timeline.row(@intCast(index));
        if (row.state == .running or row.state == .pending) {
            stable_end = @min(stable_end, row.index);
        }
        lines.key = .{ .item = row.index, .part = 0 };
        try draw_row(lines, row);
    }
    if (app.notice().len > 0) {
        lines.key = .{ .item = count, .part = 0 };
        try lines.put(app.notice(), lines.s_dim(), false);
        try lines.newline();
    }
    return stable_end;
}

fn draw_row(lines: *Lines, row: timeline.RowView) !void {
    const body = markdown.clip_utf8(row.body, BODY_BYTES_MAX);
    switch (row.kind) {
        .user_message, .agent_message => {
            if (body.len == 0 and row.extra.len == 0) return;
            const label = if (row.kind == .user_message) "You: " else "Assistant: ";
            try lines.put(label, lines.s_bold(), true);
            const indent: u16 = if (label.len + 2 <= lines.width) @intCast(label.len) else 0;
            try lines.put_text(body, row.kind == .agent_message, lines.s_normal(), indent);
            if (row.kind == .agent_message and row.extra.len > 0) {
                try lines.text_newline(indent);
                const details = markdown.clip_utf8(row.extra, BODY_BYTES_MAX);
                try lines.put_text(details, false, lines.s_dim(), indent);
            }
        },
        .tool_call, .command => {
            const mark: []const u8 = switch (row.state) {
                .completed => "✓ ",
                .failed => "✗ ",
                .pending, .running => "… ",
            };
            try lines.put(mark, lines.s_bold(), false);
            try lines.put(row.title, lines.s_normal(), false);
            const end = std.mem.findAny(u8, row.subject, "\r\n") orelse row.subject.len;
            const subject = row.subject[0..end];
            if (subject.len > 0 and lines.column + 1 < lines.width) {
                try lines.put(" ", lines.s_normal(), false);
                try lines.put(subject, lines.s_normal(), false);
            }
        },
        .notice, .compaction, .request => {
            if (row.kind == .request and row.state != .running) return;
            const label = if (row.kind == .request) "Waiting for input: " else "Notice: ";
            try lines.put(label, lines.s_dim(), true);
            try lines.put_text(if (body.len > 0) body else row.title, false, lines.s_dim(), 0);
        },
        else => return,
    }
    try lines.newline();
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

fn layout_editor_rule(
    lines: *Lines,
    focused: bool,
    busy: bool,
    overflow_lines: usize,
) !void {
    const border_color = if (focused) lines.palette.border_focus else lines.palette.border;
    const rule_style: Style = .{ .fg = border_color };
    var label_buf: [64]u8 = undefined;
    const label: []const u8 = if (busy and overflow_lines > 0)
        std.mem.print(&label_buf, "… Working · ↑ {d} more", .{overflow_lines}) catch "… Working"
    else if (busy)
        "… Working"
    else if (overflow_lines > 0)
        std.mem.print(&label_buf, "↑ {d} more", .{overflow_lines}) catch ""
    else
        "";
    const label_style: Style = if (busy)
        .{ .fg = lines.palette.tool, .mods = .{ .bold = true } }
    else
        .{ .fg = lines.palette.muted, .mods = .{ .dim = true } };
    try lines.put_rule(label, label_style, rule_style, .default);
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
    if (total == 0) {
        try lines.put("  No matching commands", .{ .fg = lines.palette.muted, .bg = bg, .mods = .{ .dim = true } }, false);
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
        const name_style: Style = if (chosen)
            .{ .fg = lines.palette.strong, .bg = row_bg, .mods = .{ .bold = true, .selection = true } }
        else
            .{ .fg = lines.palette.text, .bg = row_bg };
        const desc_style: Style = if (chosen)
            .{ .fg = lines.palette.strong, .bg = row_bg, .mods = .{ .bold = true, .selection = true } }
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
        try lines.put(indicator, .{ .fg = lines.palette.muted, .bg = bg, .mods = .{ .dim = true } }, false);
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

fn usage_footer(lines: *Lines, usage: *const ProviderUsage) UsageError!void {
    var buffer: [ProviderUsage.TEXT_BYTES_MAX]u8 = undefined;
    if (usage.snapshot) |*snapshot| {
        if (snapshot.count > 0) {
            const line = usage.compact(&snapshot.rows()[0], &buffer);
            const style: Style = if (snapshot.state == .stale) lines.s_dim() else lines.s_normal();
            if (line.label.len != 0) {
                try lines.put(line.label, style, false);
                try lines.put(" ", style, false);
            }
            try lines.put(line.value, style, false);
            try lines.put(" | ", lines.s_dim(), false);
        }
    }
    const hint = if (usage.website() != null) "F3: ChatGPT usage" else "F3: usage";
    try lines.put(hint, lines.s_dim(), false);
    try lines.newline();
}

fn footer(lines: *Lines, app: *const App) !void {
    var context_buffer: [32]u8 = undefined;
    var cost_buffer: [32]u8 = undefined;
    const stats = &app.status;
    const context = if (stats.context_percent()) |percent|
        try std.mem.print(&context_buffer, " | ctx {d}%", .{percent})
    else
        "";
    const cost = if (stats.cost) |value|
        std.mem.print(&cost_buffer, "${d:.2}", .{value}) catch "$?"
    else
        "$?";
    const tools_chip: []const u8 = switch (app.tools_mode()) {
        .all => " | tools:all",
        .codemode => "",
    };
    // Keep the right-hand stats visible even if a generated title or model name is long.
    var tail_buffer: [128]u8 = undefined;
    const tail = try std.mem.print(&tail_buffer, " · {s} | {s}{s}{s} | {s} | {s}", .{
        app.setting_value(.effort),
        app.setting_value(.mode),
        tools_chip,
        context,
        cost,
        if (app.busy) "running" else "idle",
    });
    const width = lines.width;
    const names_width = width -| @as(u16, @intCast(tail.len - 1));
    if (names_width > 4) {
        lines.width = @max(1, names_width / 2);
        try lines.put(app.title(), lines.s_dim(), false);
        lines.width = names_width - 3;
        try lines.put(" | ", lines.s_dim(), false);
        const model = stats.model_chip_name();
        lines.width = names_width;
        try lines.put(if (model.len > 0) model else "model ?", lines.s_dim(), false);
    }
    lines.width = width;
    try lines.put(tail, lines.s_dim(), false);
    try lines.newline();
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
) tty.Error!void {
    // Explicit LF on the primary screen enters real scrollback on terminals which do not
    // save lines displaced by CSI S. Never spool a still-changing assistant or tool row.
    const first = tail_start -| SCROLLBACK_LINES_MAX;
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
    }
}

pub fn draw(
    screen: *Screen,
    arena: Allocator,
    terminal: *tty.Tty,
    app: *App,
    size: tty.CellSize,
    method: cells.WidthMethod,
    depth: diff.Depth,
    now_s: i64,
) !void {
    const width = @max(1, @min(size.columns, cells.COLS_MAX));
    const height = @max(1, @min(size.rows, cells.ROWS_MAX));
    const pal = theme.palette(app.theme_preset);
    var chat = Lines.init(arena, width - 1, method, depth, pal);
    var prompt = Lines.init(arena, width, method, depth, pal);
    var status = Lines.init(arena, width, method, depth, pal);
    try footer(&status, app);
    const usage_available = app.status.usage.available();
    if (usage_available) try usage_footer(&status, &app.status.usage);
    const workflow_available = app.workflow_text().len > 0;
    if (workflow_available) {
        try status.put(app.workflow_text(), status.s_dim(), false);
        try status.newline();
    }
    const cursor = try layout_prompt(&prompt, &app.editor);
    const wanted_status: u16 = 1 +
        @as(u16, @intFromBool(usage_available)) +
        @as(u16, @intFromBool(workflow_available));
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
    if (app.command_popup.open and area_above_prompt > 0 and app.setting == null and
        !app.status.usage.shown and !app.resume_picker.open and !app.help_overlay.open)
    {
        try layout_command_popup(&cmd_lines, &app.command_popup, area_above_prompt);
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
        try terminal.write(CLEAR);
        try draw_lines(terminal, &chat, 0, @min(chat.lines.items.len, text_rows), 0);
    } else if (app.help_overlay.open) {
        chat.width = width;
        try layout_help(&chat, app, text_rows);
        try terminal.write(CLEAR);
        try draw_lines(terminal, &chat, 0, @min(chat.lines.items.len, text_rows), 0);
    } else if (app.resume_picker.open) {
        chat.width = width;
        try layout_resume(&chat, app, text_rows, now_s);
        try terminal.write(CLEAR);
        try draw_lines(terminal, &chat, 0, @min(chat.lines.items.len, text_rows), 0);
    } else if (app.setting) |setting| {
        try layout_settings(&chat, app, setting, text_rows);
        if (app.notice().len > 0) {
            try chat.put(app.notice(), chat.s_dim(), false);
            try chat.newline();
        }
        try terminal.write(CLEAR);
        try draw_lines(terminal, &chat, 0, @min(chat.lines.items.len, text_rows), 0);
    } else {
        const stable_end = try layout_chat(&chat, app);
        const count = chat.lines.items.len;
        if (popup_rows == 0) {
            try screen.spool(terminal, &chat, height, count -| area_above_prompt, stable_end);
        }
        try terminal.write(CLEAR);
        const tail_start = count -| chat_rows;
        app.page_offset = @intCast(@min(app.page_offset, tail_start));
        const end = count - app.page_offset;
        try draw_lines(terminal, &chat, end -| chat_rows, end, 0);
        if (popup_rows > 0) {
            try draw_lines(terminal, &cmd_lines, 0, popup_rows, chat_rows);
        }
        if (frame_rows == 2) {
            const focused = !app.command_popup.open;
            const overflow = prompt.lines.items.len -| PROMPT_ROWS_MAX;
            var top_rule = Lines.init(arena, width, method, depth, pal);
            try layout_editor_rule(&top_rule, focused, app.busy, overflow);
            try draw_lines(terminal, &top_rule, 0, 1, frame_top_row);
            var bottom_rule = Lines.init(arena, width, method, depth, pal);
            try layout_editor_rule(&bottom_rule, focused, false, 0);
            try draw_lines(terminal, &bottom_rule, 0, 1, frame_bottom_row);
        }
        try draw_lines(terminal, &prompt, prompt_start, prompt_start + prompt_rows, prompt_row);
        if (hint_rows > 0) {
            var hint = Lines.init(arena, width, method, depth, pal);
            try hint.put(KEY_HINT_LINE, hint.s_dim(), false);
            try hint.newline();
            try draw_lines(terminal, &hint, 0, 1, hint_row);
        }
    }
    try draw_lines(terminal, &status, 0, status_rows, text_rows);
    const show_cursor = app.setting == null and !app.status.usage.shown and
        !app.resume_picker.open and !app.help_overlay.open and prompt_rows > 0;
    if (show_cursor) {
        try at(terminal, @intCast(prompt_row + cursor.y - prompt_start), cursor.x);
        try terminal.write("\x1b[?25h");
    }
    try terminal.write(SYNC_END);
    try terminal.flush();
}

fn draw_lines(
    terminal: *tty.Tty,
    lines: *const Lines,
    first: usize,
    end: usize,
    row: u16,
) tty.Error!void {
    for (first..end, 0..) |index, offset| {
        try at(terminal, row + @as(u16, @intCast(offset)), 0);
        try terminal.write(lines.row_text(index));
    }
}

pub fn finish(terminal: *tty.Tty, height: u16) tty.Error!void {
    try at(terminal, height -| 1, 0);
    try terminal.write("\r\n");
    try terminal.flush();
}
