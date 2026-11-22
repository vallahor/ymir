//! The text input, on one line or on many: a caret, a selection, keys, a paste as one edit, and
//! the pointer (a press places the caret, a drag selects, Shift+press extends), and the IME
//! (its composition shows at the caret, underlined, and goes in only when it commits). The text
//! lives in a buffer that the caller owns, with a fixed capacity; the caret and the selection
//! live in the retained store. The caret goes to the renderer in the frame's extras (a terminal
//! moves its cursor there), so the text of the frame is the same in cells and in pixels.

const std = @import("std");
const metrics = @import("metrics.zig");
const command = @import("command.zig");
const event_file = @import("event.zig");
const id_file = @import("id.zig");
const context = @import("context.zig");
const element = @import("element.zig");

const Context = context.Context;
const Error = context.Error;
const Id = id_file.Id;
const Key = id_file.Key;
const Point = metrics.Point;
const SourceLocation = std.lang.SourceLocation;

const assert = std.debug.assert;

/// The text of an input: the caller's bytes, a fixed capacity.
pub const TextBuffer = struct {
    bytes: []u8,
    len: u32 = 0,
    /// A caret the caller set with the text: the input moves its caret there (and drops its
    /// selection) in its next frame. `set` puts it at the end.
    caret_to: ?u32 = null,

    pub fn init(bytes: []u8) TextBuffer {
        assert(bytes.len <= std.math.maxInt(u32));
        return .{ .bytes = bytes };
    }

    pub fn text(buffer: *const TextBuffer) []const u8 {
        return buffer.bytes[0..buffer.len];
    }

    pub fn set(buffer: *TextBuffer, value: []const u8) error{NoSpaceLeft}!void {
        if (value.len > buffer.bytes.len) return error.NoSpaceLeft;
        @memcpy(buffer.bytes[0..value.len], value);
        buffer.len = @intCast(value.len);
        buffer.caret_to = buffer.len;
    }

    /// Replaces the bytes from `start` to `end` with `value`, cut at a codepoint boundary to
    /// the space that is left. Returns the bytes that went in.
    pub fn replace(buffer: *TextBuffer, start: u32, end: u32, value: []const u8) u32 {
        assert(start <= end);
        assert(end <= buffer.len);
        const room = buffer.bytes.len - (buffer.len - (end - start));
        const fit = fit_codepoints(value, room);
        const tail_len = buffer.len - end;
        const new_end = start + fit;
        @memmove(buffer.bytes[new_end..][0..tail_len], buffer.bytes[end..][0..tail_len]);
        @memcpy(buffer.bytes[start..][0..fit], value[0..fit]);
        buffer.len = new_end + tail_len;
        return fit;
    }
};

/// The longest start of `bytes` that ends on a codepoint boundary and has at most `room` bytes.
fn fit_codepoints(bytes: []const u8, room: usize) u32 {
    if (bytes.len <= room) return @intCast(bytes.len);
    var end = room;
    // A codepoint has at most 4 bytes: at most 3 continuation bytes to step back over.
    for (0..4) |_| {
        if (end == 0) break;
        if (bytes[end] & 0xc0 != 0x80) break;
        end -= 1;
    }
    return @intCast(end);
}

fn previous_boundary(bytes: []const u8, at: u32) u32 {
    if (at == 0) return 0;
    var index = at - 1;
    for (0..3) |_| {
        if (index == 0) break;
        if (bytes[index] & 0xc0 != 0x80) break;
        index -= 1;
    }
    return index;
}

fn next_boundary(bytes: []const u8, at: u32) u32 {
    if (at >= bytes.len) return @intCast(bytes.len);
    const length = std.unicode.utf8ByteSequenceLength(bytes[at]) catch 1;
    return @intCast(@min(bytes.len, at + length));
}

fn line_start(bytes: []const u8, at: u32) u32 {
    const found = std.mem.findScalarLast(u8, bytes[0..at], '\n') orelse return 0;
    return @intCast(found + 1);
}

fn line_end(bytes: []const u8, at: u32) u32 {
    const found = std.mem.findScalar(u8, bytes[at..], '\n') orelse return @intCast(bytes.len);
    return @intCast(at + found);
}

fn line_index(bytes: []const u8, at: u32) u32 {
    return @intCast(std.mem.count(u8, bytes[0..at], "\n"));
}

fn codepoints(bytes: []const u8) u32 {
    return @intCast(std.unicode.utf8CountCodepoints(bytes) catch bytes.len);
}

/// The byte `column` codepoints after `start`, not past the end of its line.
fn at_column(bytes: []const u8, start: u32, column: u32) u32 {
    const end = line_end(bytes, start);
    var at = start;
    var count: u32 = 0;
    while (count < column and at < end) : (count += 1) at = next_boundary(bytes, at);
    return at;
}

/// The caret and the selection: the bytes between `anchor` and `caret`.
const Edit = struct {
    caret: u32 = 0,
    anchor: u32 = 0,
    /// The first line in view (many lines).
    top_line: u32 = 0,
    /// One line: the first byte in view, on a codepoint edge of the caret's line.
    first: u32 = 0,
    /// One line: the width of the text before `first`, in the frame's unit (cells in a
    /// terminal). The view moves sideways by it so the caret stays in the box.
    scroll_x: f32 = 0,

    fn selection(edit: Edit) struct { u32, u32 } {
        return .{ @min(edit.caret, edit.anchor), @max(edit.caret, edit.anchor) };
    }

    fn selected(edit: Edit) bool {
        return edit.caret != edit.anchor;
    }

    fn move(edit: *Edit, at: u32, extend: bool) void {
        edit.caret = at;
        if (!extend) edit.anchor = at;
    }
};

/// What Enter does in an input of many lines.
pub const EnterKey = enum(u8) {
    /// Enter types a new line.
    new_line,
    /// Enter submits; Shift+Enter and Alt+Enter type a new line (a legacy terminal sends
    /// Shift+Enter as Enter, and Alt+Enter as Escape and Enter, which its parser reads as Alt).
    submit,
};

pub const InputOptions = struct {
    key: Key = .none,
    tag: []const u8 = "",
    role: metrics.TextRole = .ui,
    /// Many lines: Enter types a new line. One line: Enter submits, and a paste puts spaces for
    /// its new lines.
    multiline: bool = false,
    enter: EnterKey = .new_line,
    /// Many lines: Up on the first line and Down on the last line stay for the caller, which
    /// steps a history with them.
    history_keys: bool = false,
    /// Null: the focus follows Tab and the pointer. True: the input takes the focus in this
    /// frame; false: it gives the focus up. A screen with its own focus model sets it.
    focus: ?bool = null,
    /// The lines in view (many lines); the view follows the caret.
    lines: u16 = 1,
    width: element.Sizing = .grow,
    placeholder: []const u8 = "",
    disabled: bool = false,
    tab_index: u16 = 0,
};

pub const InputResult = struct {
    /// The text changed in this frame.
    changed: bool = false,
    /// Enter on one line, or Enter with `enter = .submit`.
    submitted: bool = false,
    /// The input holds the focus after this frame's events (a press may give it).
    focused: bool = false,
};

/// A text input over `buffer`. Tab reaches it and leaves it; Escape drops a selection.
pub fn text_input(
    ctx: *Context,
    src: SourceLocation,
    buffer: *TextBuffer,
    options: InputOptions,
) Error!InputResult {
    assert(options.lines > 0);
    if (!options.multiline) assert(options.lines == 1);
    const id = try ctx.make_id(src, options.key);
    if (options.focus) |wanted| {
        if (wanted) {
            ctx.focus = id;
        } else if (ctx.focus == id) {
            ctx.focus = .none;
        }
    }
    const hit = try element.interact(ctx, src, id, .{
        .tab = .field,
        .tab_index = options.tab_index,
        .disabled = options.disabled,
        .click = false,
    });
    const edit = try ctx.state(Edit, id, 0, .{ .caret = buffer.len, .anchor = buffer.len });
    if (buffer.caret_to) |at| {
        edit.move(@min(at, buffer.len), false);
        buffer.caret_to = null;
    }
    edit.caret = @min(edit.caret, buffer.len);
    edit.anchor = @min(edit.anchor, buffer.len);
    var result: InputResult = .{};
    const line_height = ctx.text_size(options.role, " ").height;
    const padding: f32 = @floatFromInt(element.box_padding(&ctx.metrics, .xs, .thin));
    const caret_width: f32 = @floatFromInt(ctx.metrics.border(.thin));
    if (hit.target) |target| {
        const origin: Point = .{ .x = target.box.x + padding, .y = target.box.y + padding };
        pointer(ctx, src, target, buffer.text(), edit, origin, line_height, options.role);
    }
    if (hit.focused) {
        result = keys(ctx, src, buffer, edit, options);
    }
    result.focused = hit.focused;
    // The view follows the caret.
    const caret_line = line_index(buffer.text(), edit.caret);
    if (caret_line < edit.top_line) edit.top_line = caret_line;
    if (caret_line >= edit.top_line + options.lines) edit.top_line = caret_line + 1 - options.lines;
    // A view that grew shows the lines above it again.
    const last_line = line_index(buffer.text(), buffer.len);
    if (last_line + 1 < edit.top_line + options.lines) {
        edit.top_line = (last_line + 1) -| options.lines;
    }
    // One line: the view moves sideways with the caret, in the width of the last layout.
    edit.first = 0;
    if (options.multiline) {
        edit.scroll_x = 0;
    } else if (hit.target) |target| {
        const text = buffer.text();
        const start = line_start(text, edit.caret);
        const line = text[start..line_end(text, edit.caret)];
        const inner = target.box.width - padding * 2;
        const first, edit.scroll_x = follow_caret(ctx, options.role, line, .{
            .caret = edit.caret - start,
            .scroll_x = edit.scroll_x,
            .inner = inner,
            .caret_width = caret_width,
        });
        edit.first = start + first;
    } else {
        edit.scroll_x = 0;
        // The first frame has no width yet: the next one places the view.
        if (buffer.len > 0) ctx.refresh(src);
    }

    const resolved = element.resolve(ctx, .input, .xs, .{
        .hover = hit.hovered,
        .focus = hit.focused,
        .disabled = options.disabled,
    });
    const height = line_height * @as(f32, @floatFromInt(options.lines)) + padding * 2;
    try element.styled_open(ctx, id, resolved, .{
        .tag = options.tag,
        .semantic = .text_field,
        .direction = .column,
        .padding = .xs,
        .width = options.width,
        .height = .{ .fixed = height },
        .clip_x = true,
        .clip_y = true,
    });
    if (buffer.len == 0 and !hit.focused and options.placeholder.len > 0) {
        _ = try element.label(ctx, src, options.placeholder, .{ .role = options.role, .color = .faint, .wrap = .none });
    } else {
        const composition = if (hit.focused) ctx.composition()[0] else "";
        try draw_lines(ctx, src, buffer.text(), edit.*, .{
            .focused = hit.focused,
            .color = resolved.text(),
            .composition = composition,
        }, options);
    }
    ctx.close();

    if (hit.focused) {
        const text = buffer.text();
        const start = line_start(text, edit.caret);
        const composition, const composition_cursor = ctx.composition();
        // The caret stands at the IME's cursor in the composition.
        const prefix = ctx.text_size(options.role, text[start..edit.caret]).width +
            ctx.text_size(options.role, composition[0..composition_cursor]).width;
        const row: f32 = @floatFromInt(caret_line - edit.top_line);
        ctx.set_caret(id, .{ .box = .{
            .x = padding + prefix - edit.scroll_x,
            .y = padding + row * line_height,
            .width = caret_width,
            .height = line_height,
        } });
    }
    return result;
}

const Follow = struct {
    /// The caret's byte in the line.
    caret: u32,
    /// The offset of the last frame.
    scroll_x: f32,
    /// The width for the text in the box.
    inner: f32,
    caret_width: f32,
};

/// The view of one line after the caret moved: the first byte in view and the width before it.
/// The caret stays inside `inner`; a view with room after the end of the text moves back to show
/// more of its start. A line that fits has no offset.
fn follow_caret(
    ctx: *Context,
    role: metrics.TextRole,
    line: []const u8,
    follow: Follow,
) struct { u32, f32 } {
    assert(follow.caret <= line.len);
    const total = ctx.text_size(role, line).width;
    if (total + follow.caret_width <= follow.inner) return .{ 0, 0 };
    const caret_x = ctx.text_size(role, line[0..follow.caret]).width;
    const lowest = @max(0, caret_x + follow.caret_width - follow.inner);
    const highest = @max(lowest, @min(caret_x, total + follow.caret_width - follow.inner));
    const wanted = std.math.clamp(follow.scroll_x, lowest, highest);
    // The first codepoint edge at or after `wanted`, not past the caret: a grapheme is never cut
    // at the left edge. Each step passes at least one byte.
    var at: u32 = 0;
    var width: f32 = 0;
    while (at < follow.caret and width < wanted) {
        at = next_boundary(line, at);
        width = ctx.text_size(role, line[0..at]).width;
    }
    return .{ at, width };
}

const LinesLook = struct {
    focused: bool,
    color: command.ColorToken,
    /// The IME's text that has not committed: it shows at the caret, underlined.
    composition: []const u8,
};

/// The lines in view; the selection on each line is a box with the text selection fill. A
/// composition takes the place of the selection: it shows between the two parts of the
/// caret's line.
fn draw_lines(
    ctx: *Context,
    src: SourceLocation,
    text: []const u8,
    edit: Edit,
    look: LinesLook,
    options: InputOptions,
) Error!void {
    const selection_start, const selection_end = edit.selection();
    const composing = look.focused and look.composition.len > 0;
    const show_selection = look.focused and edit.selected() and !composing;
    const color = look.color;
    var start: u32 = 0;
    var line: u32 = 0;
    // A line per new line, at most one per byte and one more.
    while (line <= text.len) : (line += 1) {
        const end = line_end(text, start);
        if (line >= edit.top_line + options.lines) break;
        if (line >= edit.top_line) {
            _ = try element.box_begin(ctx, src, .{ .key = .{ .number = line } });
            // One line moved sideways starts at its first byte in view.
            const from = if (edit.first > start and edit.first <= end) edit.first else start;
            const caret_here = composing and edit.caret >= from and edit.caret <= end;
            // With no selection the line is one text.
            const a = if (show_selection) std.math.clamp(selection_start, from, end) else end;
            const b = if (show_selection) std.math.clamp(selection_end, from, end) else end;
            const parts = if (caret_here)
                [3][]const u8{ text[from..edit.caret], look.composition, text[edit.caret..end] }
            else
                [3][]const u8{ text[from..a], text[a..b], text[b..end] };
            for (parts, 0..) |part, index| {
                if (part.len == 0) continue;
                if (index == 1 and caret_here) {
                    _ = try element.label(ctx, src, part, .{
                        .key = .{ .number = index },
                        .role = options.role,
                        .color = color,
                        .mods = .{ .underline = true },
                        .wrap = .none,
                    });
                    continue;
                }
                const chosen = index == 1 and show_selection;
                if (chosen) {
                    _ = try element.box_begin(ctx, src, .{
                        .key = .{ .text = "selection" },
                        .fill = .text_selection,
                    });
                }
                _ = try element.label(ctx, src, part, .{
                    .key = .{ .number = index },
                    .role = options.role,
                    .color = color,
                    .wrap = .none,
                });
                if (chosen) element.box_end(ctx);
            }
            element.box_end(ctx);
        }
        if (end >= text.len) break;
        start = end + 1;
    }
}

/// The byte under `position`: its line from the top line, then the nearest codepoint edge.
fn byte_at(
    ctx: *Context,
    text: []const u8,
    edit: Edit,
    origin: Point,
    line_height: f32,
    role: metrics.TextRole,
    position: Point,
) u32 {
    const rows = @max(0, @floor((position.y - origin.y) / line_height));
    const wanted = edit.top_line + @as(u32, @intFromFloat(@min(rows, @as(f32, @floatFromInt(text.len)))));
    var start: u32 = 0;
    var line: u32 = 0;
    while (line < wanted) : (line += 1) {
        const end = line_end(text, start);
        if (end >= text.len) break;
        start = end + 1;
    }
    const end = line_end(text, start);
    const x = position.x - origin.x + edit.scroll_x;
    var at = start;
    while (at < end) {
        const next = next_boundary(text, at);
        const left = ctx.text_size(role, text[start..at]).width;
        const right = ctx.text_size(role, text[start..next]).width;
        if (x < (left + right) / 2) break;
        at = next;
    }
    return at;
}

/// A left press places the caret (Shift keeps the anchor) and takes the capture; a drag with
/// the capture moves the caret.
fn pointer(
    ctx: *Context,
    src: SourceLocation,
    target: context.Target,
    text: []const u8,
    edit: *Edit,
    origin: Point,
    line_height: f32,
    role: metrics.TextRole,
) void {
    for (ctx.frame_events()) |*event| {
        switch (event.data) {
            .mouse => |mouse| {
                if (mouse.button != .left) continue;
                if (ctx.match(event, target) != .yes) continue;
                ctx.handle(event, src);
                switch (mouse.action) {
                    .press => {
                        const at = byte_at(ctx, text, edit.*, origin, line_height, role, mouse.position);
                        edit.move(at, mouse.mods.shift);
                        ctx.capture_set(target.id);
                    },
                    .release => ctx.capture_release(target.id),
                }
            },
            .motion => |motion| {
                if (ctx.capture != target.id) continue;
                if (ctx.match(event, target) != .yes) continue;
                ctx.handle(event, src);
                edit.caret = byte_at(ctx, text, edit.*, origin, line_height, role, motion.position);
            },
            else => {},
        }
    }
}

/// The keys and pastes of a focused input. While the IME composes, the keys with no text are
/// its own (Enter, Backspace and the arrows edit the composition): the input drops them. The
/// commit is a key with its text.
fn keys(
    ctx: *Context,
    src: SourceLocation,
    buffer: *TextBuffer,
    edit: *Edit,
    options: InputOptions,
) InputResult {
    var result: InputResult = .{};
    var composing = ctx.composing_at_begin;
    for (ctx.frame_events()) |*event| {
        if (event.handled) continue;
        switch (event.data) {
            .compose => |compose| {
                composing = compose.text.len > 0;
                ctx.handle(event, src);
            },
            .paste => |paste| {
                const pasted = ctx.event_text(paste.text);
                if (options.multiline) {
                    insert(buffer, edit, pasted);
                } else {
                    insert_one_line(buffer, edit, pasted);
                }
                result.changed = true;
                ctx.handle(event, src);
            },
            .key => |key| {
                if (composing) {
                    if (key.text.len == 0) {
                        ctx.handle(event, src);
                        continue;
                    }
                    composing = false;
                }
                if (key_edit(ctx, buffer, edit, key, options, &result)) ctx.handle(event, src);
            },
            else => {},
        }
    }
    return result;
}

fn insert(buffer: *TextBuffer, edit: *Edit, text: []const u8) void {
    const start, const end = edit.selection();
    const added = buffer.replace(start, end, text);
    edit.move(start + added, false);
}

/// A paste on one line: each new line becomes a space, in one edit.
fn insert_one_line(buffer: *TextBuffer, edit: *Edit, text: []const u8) void {
    const start, const end = edit.selection();
    var at = start;
    var rest = text;
    var first = true;
    // One part per line of the paste, bounded by its bytes.
    for (0..text.len + 1) |_| {
        const cut = std.mem.findScalar(u8, rest, '\n');
        const part = std.mem.trimEnd(u8, rest[0 .. cut orelse rest.len], "\r");
        const removed = if (first) end - start else 0;
        first = false;
        at += buffer.replace(at, at + removed, part);
        const next = cut orelse break;
        at += buffer.replace(at, at, " ");
        rest = rest[next + 1 ..];
    }
    edit.move(at, false);
}

/// One key; true when the input took it.
fn key_edit(
    ctx: *Context,
    buffer: *TextBuffer,
    edit: *Edit,
    key: event_file.Key,
    options: InputOptions,
    result: *InputResult,
) bool {
    const text = buffer.text();
    const mods = key.mods;
    const multiline = options.multiline;
    if (key.code == .enter and multiline and options.enter == .submit) {
        if (mods.is_none()) {
            result.submitted = true;
            return true;
        }
        const new_line_mods: event_file.Modifiers = .{ .shift = mods.shift, .alt = mods.alt };
        if (!mods.eql(new_line_mods)) return false;
        insert(buffer, edit, "\n");
        result.changed = true;
        return true;
    }
    if (mods.alt) return false;
    // Ctrl, or Super (the Command key of macOS): the edit shortcuts.
    if (mods.ctrl or mods.super) {
        if (mods.ctrl and mods.super) return false;
        if (key.code != .codepoint) return false;
        switch (key.codepoint) {
            'a' => {
                edit.anchor = 0;
                edit.caret = buffer.len;
            },
            'c', 'x' => {
                const start, const end = edit.selection();
                if (start == end) return false;
                ctx.copy(text[start..end]) catch return false;
                if (key.codepoint == 'x') {
                    insert(buffer, edit, "");
                    result.changed = true;
                }
            },
            else => return false,
        }
        return true;
    }
    const extend = mods.shift;
    switch (key.code) {
        .codepoint => {
            const typed = ctx.event_text(key.text);
            if (typed.len == 0) return false;
            insert(buffer, edit, typed);
            result.changed = true;
        },
        .enter => {
            if (!multiline) {
                result.submitted = true;
                return true;
            }
            if (extend) return false;
            insert(buffer, edit, "\n");
            result.changed = true;
        },
        .backspace, .delete => {
            if (!edit.selected()) {
                if (key.code == .backspace) {
                    edit.anchor = previous_boundary(text, edit.caret);
                } else {
                    edit.anchor = next_boundary(text, edit.caret);
                }
            }
            if (!edit.selected()) return true;
            insert(buffer, edit, "");
            result.changed = true;
        },
        .left => {
            const start, _ = edit.selection();
            const at = if (edit.selected() and !extend) start else previous_boundary(text, edit.caret);
            edit.move(at, extend);
        },
        .right => {
            _, const end = edit.selection();
            const at = if (edit.selected() and !extend) end else next_boundary(text, edit.caret);
            edit.move(at, extend);
        },
        .home => edit.move(line_start(text, edit.caret), extend),
        .end => edit.move(line_end(text, edit.caret), extend),
        .up, .down => {
            if (!multiline) return false;
            const start = line_start(text, edit.caret);
            const column = codepoints(text[start..edit.caret]);
            if (options.history_keys and !extend) {
                if (key.code == .up and start == 0) return false;
                if (key.code == .down and line_end(text, edit.caret) >= text.len) return false;
            }
            if (key.code == .up) {
                if (start == 0) {
                    edit.move(0, extend);
                } else {
                    edit.move(at_column(text, line_start(text, start - 1), column), extend);
                }
            } else {
                const end = line_end(text, edit.caret);
                if (end >= text.len) {
                    edit.move(@intCast(text.len), extend);
                } else {
                    edit.move(at_column(text, end + 1, column), extend);
                }
            }
        },
        .escape => {
            if (!edit.selected()) return false;
            edit.anchor = edit.caret;
        },
        else => return false,
    }
    return true;
}

const testing = std.testing;

test "ymui text: the buffer cuts an insert at a codepoint boundary" {
    var bytes: [6]u8 = undefined;
    var buffer: TextBuffer = .init(&bytes);
    try buffer.set("ab");
    try testing.expectEqual(2, buffer.replace(1, 1, "xy"));
    try testing.expectEqualStrings("axyb", buffer.text());
    // "é" has two bytes and one byte is left: it does not go in.
    try testing.expectEqual(1, buffer.replace(4, 4, "zé"));
    try testing.expectEqualStrings("axybz", buffer.text());
    try testing.expectEqual(0, buffer.replace(5, 5, "é"));
    try testing.expectEqual(0, buffer.replace(0, 5, ""));
    try testing.expectEqualStrings("", buffer.text());
    try testing.expectError(error.NoSpaceLeft, buffer.set("1234567"));
}

test "ymui text: lines and columns" {
    const text = "ab\ncdé\n";
    try testing.expectEqual(3, line_start(text, 5));
    try testing.expectEqual(7, line_end(text, 3));
    try testing.expectEqual(2, line_index(text, 8));
    try testing.expectEqual(5, at_column(text, 3, 2));
    try testing.expectEqual(7, at_column(text, 3, 9));
    try testing.expectEqual(5, previous_boundary(text, 7));
    try testing.expectEqual(7, next_boundary(text, 5));
}
