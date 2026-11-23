//! Lay out the chat in terminal cells. Write displaced chat lines to the primary scrollback.
const std = @import("std");
const markdown = @import("ymir_app").markdown;
const timeline = @import("ymir_client").timeline;
const App = @import("app.zig");
const cells = @import("cells.zig");
const tty = @import("tty.zig");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Screen = @This();

const BODY_BYTES_MAX = 64 << 10;
const CHAT_BYTES_MAX = 2 << 20;
const CHAT_ITEMS_MAX = 4096;
const SCROLLBACK_LINES_MAX = 2048;
const PROMPT_ROWS_MAX = 8;
const CLEAR = "\x1b[0m\x1b[2J";
const RESET = "\x1b[0m";
const SYNC_START = "\x1b[?2026h\x1b[?25l";
const SYNC_END = "\x1b[?2026l";

const Style = enum {
    normal,
    bold,
    dim,
    code,

    fn sequence(style: Style) []const u8 {
        return switch (style) {
            .normal => RESET,
            .bold => "\x1b[1m",
            .dim => "\x1b[2m",
            .code => "\x1b[7m",
        };
    }
};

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

const Lines = struct {
    output: Writer.Allocating,
    lines: std.ArrayList(Line) = .empty,
    method: cells.WidthMethod,
    style: Style = .normal,
    width: u16,
    column: u16 = 0,
    key: Key = .{ .item = 0, .part = 0 },

    fn init(arena: Allocator, width: u16, method: cells.WidthMethod) Lines {
        return .{ .output = .init(arena), .width = width, .method = method };
    }

    fn row_text(lines: *const Lines, index: usize) []const u8 {
        const start = if (index > 0) lines.lines.items[index - 1].end else 0;
        return lines.output.writer.buffer[start..lines.lines.items[index].end];
    }

    fn newline(lines: *Lines) !void {
        const w = &lines.output.writer;
        if (lines.style != .normal) try w.writeAll(RESET);
        try lines.lines.append(lines.output.allocator, .{
            .end = @intCast(w.end),
            .key = lines.key,
        });
        lines.key.part += 1;
        lines.column = 0;
        lines.style = .normal;
    }

    fn position(lines: *const Lines) Position {
        return .{ .x = lines.column, .y = @intCast(lines.lines.items.len) };
    }

    fn put(lines: *Lines, bytes: []const u8, style: Style, wrap: bool) !void {
        var segmenter: cells.Segmenter = .{ .text = bytes, .method = lines.method };
        const w = &lines.output.writer;
        for (0..bytes.len) |_| {
            const grapheme = segmenter.next() orelse break;
            if (lines.column + grapheme.width > lines.width) {
                if (!wrap) break;
                try lines.newline();
            }
            if (grapheme.width > lines.width) continue;
            if (lines.style != style) {
                if (lines.style != .normal and style != .normal) try w.writeAll(RESET);
                try w.writeAll(style.sequence());
                lines.style = style;
            }
            if (grapheme.too_long) {
                try w.splatByteAll(' ', grapheme.width);
            } else if (lines.method == .explicit and grapheme.first >= 0x80) {
                try w.print("\x1b]66;w={d};{s}\x1b\\", .{ grapheme.width, grapheme.slice() });
            } else {
                try w.writeAll(grapheme.slice());
            }
            lines.column += grapheme.width;
        }
    }

    fn put_text(lines: *Lines, text: []const u8, styled: bool, plain: Style) !void {
        var content = markdown.Lines.init(text, styled);
        var first = true;
        for (0..text.len) |_| {
            const line = content.next() orelse break;
            if (line.kind == .fence) continue;
            if (!first) try lines.newline();
            first = false;
            const bytes = content.bytes(line);
            if (line.kind == .code) {
                try lines.put("  ", .code, true);
                try lines.put(bytes, .code, true);
            } else if (styled) {
                var parts = markdown.Inline.init(bytes);
                for (0..bytes.len) |_| {
                    const part = parts.next() orelse break;
                    const style: Style = switch (part.kind) {
                        .bold => .bold,
                        .code => .code,
                        else => plain,
                    };
                    try lines.put(parts.bytes(part), style, true);
                }
            } else try lines.put(bytes, plain, true);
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
        try lines.put(app.notice(), .dim, false);
        try lines.newline();
    }
    return stable_end;
}

fn draw_row(lines: *Lines, row: timeline.RowView) !void {
    const body = markdown.clip_utf8(row.body, BODY_BYTES_MAX);
    switch (row.kind) {
        .user_message, .agent_message => {
            if (body.len == 0 and row.extra.len == 0) return;
            try lines.put(if (row.kind == .user_message) "You: " else "Assistant: ", .bold, true);
            try lines.put_text(body, row.kind == .agent_message, .normal);
            if (row.kind == .agent_message and row.extra.len > 0) {
                try lines.newline();
                try lines.put_text(markdown.clip_utf8(row.extra, BODY_BYTES_MAX), false, .dim);
            }
        },
        .tool_call, .command => {
            const mark: []const u8 = switch (row.state) {
                .completed => "✓ ",
                .failed => "✗ ",
                .pending, .running => "… ",
            };
            try lines.put(mark, .bold, false);
            try lines.put(row.title, .normal, false);
        },
        .notice, .compaction, .request => {
            if (row.kind == .request and row.state != .running) return;
            const label = if (row.kind == .request) "Waiting for input: " else "Notice: ";
            try lines.put(label, .dim, true);
            try lines.put_text(if (body.len > 0) body else row.title, false, .dim);
        },
        else => return,
    }
    try lines.newline();
}

fn layout_prompt(lines: *Lines, editor: *const App.Editor) !Position {
    try lines.put("> ", .bold, false);
    var cursor: Position = .{ .x = 0, .y = 0 };
    var offset: usize = 0;
    var parts = std.mem.splitScalar(u8, editor.text(), '\n');
    for (0..editor.len + 1) |index| {
        const part = parts.next() orelse break;
        if (index > 0) try lines.newline();
        if (offset <= editor.cursor and editor.cursor <= offset + part.len) {
            const cut = editor.cursor - offset;
            try lines.put(part[0..cut], .normal, true);
            cursor = lines.position();
            if (cursor.x == lines.width) {
                cursor.x = 0;
                cursor.y += 1;
            }
            try lines.put(part[cut..], .normal, true);
        } else try lines.put(part, .normal, true);
        offset += part.len + 1;
    }
    try lines.newline();
    if (cursor.y == lines.lines.items.len) try lines.newline();
    return cursor;
}

fn layout_settings(lines: *Lines, app: *const App, setting: App.Setting, height: u16) !void {
    const label: []const u8 = switch (setting) {
        .model => "Model",
        .effort => "Effort",
        .mode => "Access mode",
    };
    try lines.put("Settings / ", .bold, false);
    try lines.put(label, .bold, false);
    try lines.newline();
    try lines.put("Tab: field  Up/Down: choice  Enter: apply  Esc: close", .dim, false);
    try lines.newline();
    const count = app.choice_count(setting);
    if (count == 0) {
        try lines.put("No choices", .dim, false);
        try lines.newline();
        return;
    }
    const page = height -| 2;
    const first = app.choice -| (page -| 1);
    for (first..@min(count, first + page)) |index| {
        var buffer: [256]u8 = undefined;
        const chosen = index == app.choice;
        const style: Style = if (chosen) .bold else .normal;
        try lines.put(if (chosen) "> " else "  ", style, false);
        try lines.put(app.choice_value(&buffer, setting, @intCast(index)), style, false);
        try lines.newline();
    }
}

fn footer(lines: *Lines, app: *const App) !void {
    var context_buffer: [16]u8 = undefined;
    var cost_buffer: [32]u8 = undefined;
    const stats = &app.status;
    const window = stats.context_window;
    const context = if (stats.context_tokens != null and window > 0) context: {
        const tokens = std.math.clamp(stats.context_tokens.?, 0, window);
        const percent = @divTrunc(@as(i128, tokens) * 100, window);
        break :context std.mem.print(&context_buffer, "{d}%", .{percent}) catch unreachable;
    } else "?%";
    const cost = if (stats.cost) |value|
        std.mem.print(&cost_buffer, "${d:.4}", .{value}) catch "$?"
    else
        "$?";
    // Keep the right-hand stats visible even if a generated title or model name is long.
    var tail_buffer: [100]u8 = undefined;
    const tail = try std.mem.print(&tail_buffer, " · {s} | {s} | ctx {s} | {s} | {s}", .{
        app.setting_value(.effort),          app.setting_value(.mode), context, cost,
        if (app.busy) "running" else "idle",
    });
    const width = lines.width;
    const names_width = width -| @as(u16, @intCast(tail.len - 1));
    if (names_width > 4) {
        lines.width = @max(1, names_width / 2);
        try lines.put(app.title(), .dim, false);
        lines.width = names_width - 3;
        try lines.put(" | ", .dim, false);
        const model = stats.model_chip_name();
        lines.width = names_width;
        try lines.put(if (model.len > 0) model else "model ?", .dim, false);
    }
    lines.width = width;
    try lines.put(tail, .dim, false);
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
) !void {
    const width = @max(1, @min(size.columns, cells.COLS_MAX));
    const height = @max(1, @min(size.rows, cells.ROWS_MAX));
    var chat = Lines.init(arena, width, method);
    var prompt = Lines.init(arena, width, method);
    var status = Lines.init(arena, width, method);
    try footer(&status, app);
    const cursor = try layout_prompt(&prompt, &app.editor);
    const prompt_rows: u16 = @intCast(@min(prompt.lines.items.len, PROMPT_ROWS_MAX, height - 1));
    const prompt_start = @min(cursor.y -| (prompt_rows -| 1), prompt.lines.items.len - prompt_rows);
    const chat_rows = height - 1 - prompt_rows;
    app.page_rows = @max(1, chat_rows);

    try terminal.write(SYNC_START);
    if (screen.session_serial != app.session_serial) {
        screen.session_serial = app.session_serial;
        screen.exported = null;
    }
    if (app.setting) |setting| {
        try layout_settings(&chat, app, setting, height - 1);
        if (app.notice().len > 0) {
            try chat.put(app.notice(), .dim, false);
            try chat.newline();
        }
        try terminal.write(CLEAR);
        try draw_lines(terminal, &chat, 0, @min(chat.lines.items.len, height - 1), 0);
    } else {
        const stable_end = try layout_chat(&chat, app);
        const count = chat.lines.items.len;
        const tail_start = count -| chat_rows;
        try screen.spool(terminal, &chat, height, tail_start, stable_end);
        try terminal.write(CLEAR);
        app.page_offset = @intCast(@min(app.page_offset, tail_start));
        const end = count - app.page_offset;
        try draw_lines(terminal, &chat, end -| chat_rows, end, 0);
        try draw_lines(terminal, &prompt, prompt_start, prompt_start + prompt_rows, chat_rows);
    }
    try draw_lines(terminal, &status, 0, 1, height - 1);
    if (app.setting == null and prompt_rows > 0) {
        try at(terminal, @intCast(chat_rows + cursor.y - prompt_start), cursor.x);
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
