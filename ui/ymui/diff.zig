//! A virtual diff for one file. Compose several views to show several files.
const std = @import("std");
const clipboard = @import("clipboard.zig");
const command = @import("command.zig");
const context = @import("context.zig");
const element = @import("element.zig");
const id_file = @import("id.zig");
const scroll = @import("scroll.zig");
const assert = std.debug.assert;
const SourceLocation = std.lang.SourceLocation;
const Context = context.Context;
const Error = context.Error;

pub const PATCH_BYTES_MAX = 8 * 1024 * 1024;
pub const LINE_BYTES_MAX = 4096;
pub const LINES_MAX = 100_000;
pub const HUNKS_MAX = 4096;
pub const VISIBLE_ROWS_MAX = 24;
pub const COPY_BYTES_MAX = 64 * 1024;

pub const Kind = enum { context, added, removed };
pub const Line = struct {
    kind: Kind,
    old: ?u32 = null,
    new: ?u32 = null,
    text: []const u8,
};

/// The half-open line range in the model. Hunks partition `Model.lines` in source order.
pub const Hunk = struct { first: u32, end: u32 };
pub const Model = struct {
    old_path: []const u8 = "",
    new_path: []const u8 = "",
    hunks: []const Hunk,
    lines: []const Line,
};

pub const ParseError = error{
    PatchTooLarge,
    LineTooLong,
    TooManyLines,
    TooManyHunks,
    InvalidPatch,
    MultipleFiles,
};

const Range = struct { next: u32, remaining: u32 };
const Ranges = struct { old: Range, new: Range };

/// Parse one textual unified patch, with optional Git metadata and file headers.
/// The result borrows the input and output buffers. The buffers may change on error.
pub fn parse(text: []const u8, lines: []Line, hunks: []Hunk) ParseError!Model {
    if (text.len > PATCH_BYTES_MAX) return error.PatchTooLarge;
    var old_path: []const u8 = "";
    var new_path: []const u8 = "";
    var line_count: u32 = 0;
    var hunk_count: u32 = 0;
    var ranges: Ranges = .{
        .old = .{ .next = 0, .remaining = 0 },
        .new = .{ .next = 0, .remaining = 0 },
    };
    var input = std.mem.splitScalar(u8, text, '\n');
    for (0..text.len + 1) |_| {
        const raw = input.next() orelse break;
        const line = if (std.mem.endsWith(u8, raw, "\r")) raw[0 .. raw.len - 1] else raw;
        if (line.len > LINE_BYTES_MAX) return error.LineTooLong;
        if (std.mem.eql(u8, line, "\\ No newline at end of file")) {
            if (hunk_count == 0 or hunks[hunk_count - 1].first == line_count) {
                return error.InvalidPatch;
            }
            continue;
        }
        if (ranges.old.remaining != 0 or ranges.new.remaining != 0) {
            if (line_count == @min(lines.len, LINES_MAX)) return error.TooManyLines;
            lines[line_count] = try parse_line(line, &ranges);
            line_count += 1;
            hunks[hunk_count - 1].end = line_count;
        } else if (std.mem.startsWith(u8, line, "@@ ")) {
            if ((old_path.len == 0) != (new_path.len == 0)) return error.InvalidPatch;
            if (hunk_count == @min(hunks.len, HUNKS_MAX)) return error.TooManyHunks;
            ranges = try parse_header(line);
            hunks[hunk_count] = .{ .first = line_count, .end = line_count };
            hunk_count += 1;
        } else if (std.mem.startsWith(u8, line, "--- ")) {
            if (old_path.len != 0 or hunk_count != 0) return error.MultipleFiles;
            old_path = try parse_path(line[4..]);
        } else if (std.mem.startsWith(u8, line, "+++ ")) {
            if (old_path.len == 0 or new_path.len != 0) return error.InvalidPatch;
            new_path = try parse_path(line[4..]);
        } else if (std.mem.startsWith(u8, line, "diff --git ")) {
            if (old_path.len != 0 or hunk_count != 0) return error.MultipleFiles;
        } else if (line.len != 0) {
            if (old_path.len != 0 or hunk_count != 0) return error.InvalidPatch;
            if (!git_metadata(line)) return error.InvalidPatch;
        }
    }
    if (ranges.old.remaining != 0 or ranges.new.remaining != 0) return error.InvalidPatch;
    if ((old_path.len == 0) != (new_path.len == 0)) return error.InvalidPatch;
    return .{
        .old_path = old_path,
        .new_path = new_path,
        .lines = lines[0..line_count],
        .hunks = hunks[0..hunk_count],
    };
}

fn git_metadata(line: []const u8) bool {
    for ([_][]const u8{
        "index ",
        "old mode ",
        "new mode ",
        "deleted file mode ",
        "new file mode ",
        "similarity index ",
        "dissimilarity index ",
        "rename from ",
        "rename to ",
        "copy from ",
        "copy to ",
    }) |prefix| {
        if (std.mem.startsWith(u8, line, prefix)) return true;
    }
    return false;
}

fn parse_path(text: []const u8) ParseError![]const u8 {
    const end = std.mem.findScalar(u8, text, '\t') orelse text.len;
    if (end == 0) return error.InvalidPatch;
    return text[0..end];
}

fn parse_header(line: []const u8) ParseError!Ranges {
    assert(line.len <= LINE_BYTES_MAX);
    var fields = std.mem.splitScalar(u8, line[3..], ' ');
    const old = try parse_range(fields.next() orelse return error.InvalidPatch, '-');
    const new = try parse_range(fields.next() orelse return error.InvalidPatch, '+');
    const close = fields.next() orelse return error.InvalidPatch;
    if (!std.mem.eql(u8, close, "@@")) return error.InvalidPatch;
    if (old.remaining == 0 and new.remaining == 0) return error.InvalidPatch;
    return .{ .old = old, .new = new };
}

fn decimal(text: []const u8) ParseError!u32 {
    if (text.len == 0 or text.len > 10) return error.InvalidPatch;
    for (text) |byte| {
        if (!std.ascii.isDigit(byte)) return error.InvalidPatch;
    }
    return std.fmt.parseInt(u32, text, 10) catch return error.InvalidPatch;
}

fn parse_range(text: []const u8, sign: u8) ParseError!Range {
    if (text.len == 0 or text[0] != sign) return error.InvalidPatch;
    const comma = std.mem.findScalar(u8, text, ',') orelse text.len;
    const next = try decimal(text[1..comma]);
    const remaining = if (comma == text.len) 1 else try decimal(text[comma + 1 ..]);
    if (remaining != 0 and (next == 0 or remaining - 1 > ~next)) return error.InvalidPatch;
    return .{ .next = next, .remaining = remaining };
}

fn take_number(range: *Range) ParseError!u32 {
    if (range.remaining == 0) return error.InvalidPatch;
    const result = range.next;
    range.remaining -= 1;
    if (range.remaining != 0) range.next += 1;
    return result;
}

fn parse_line(line: []const u8, ranges: *Ranges) ParseError!Line {
    if (line.len == 0) return error.InvalidPatch;
    const text = line[1..];
    return switch (line[0]) {
        ' ' => .{
            .kind = .context,
            .old = try take_number(&ranges.old),
            .new = try take_number(&ranges.new),
            .text = text,
        },
        '+' => .{ .kind = .added, .new = try take_number(&ranges.new), .text = text },
        '-' => .{ .kind = .removed, .old = try take_number(&ranges.old), .text = text },
        else => error.InvalidPatch,
    };
}

pub const Selection = struct {
    anchor: u32,
    active: u32,

    fn first(selection: Selection) u32 {
        return @min(selection.anchor, selection.active);
    }

    fn last(selection: Selection) u32 {
        return @max(selection.anchor, selection.active);
    }
};

pub const Options = struct {
    key: id_file.Key = .none,
    tag: []const u8 = "",
    disabled: bool = false,
    tab_index: u16 = 0,
    visible_rows: u16 = 8,
};

pub const Result = struct { first: u32, end: u32, copied: bool = false };

/// Draw a unified diff. Selection indices refer to `model.lines`.
/// With a tag, the viewport is `TAG.body`, the copy button `TAG.copy`, and lines `TAG.N`.
pub fn diff(
    ctx: *Context,
    src: SourceLocation,
    model: *const Model,
    selection: *?Selection,
    options: Options,
) Error!Result {
    assert(model.lines.len <= LINES_MAX);
    assert(model.hunks.len <= HUNKS_MAX);
    assert(options.visible_rows > 0);
    assert(options.visible_rows <= VISIBLE_ROWS_MAX);
    assert(options.tag.len <= 96);
    const count: u32 = @intCast(model.lines.len);
    if (selection.*) |value| {
        if (value.last() >= count) selection.* = null;
    }
    const root = try element.box_begin(ctx, src, .{
        .key = options.key,
        .tag = options.tag,
        .direction = .column,
        .width = .grow,
        .clip_x = true,
    });
    defer ctx.close();
    const body = id_file.make(root, body_source(), .none);
    const hit = try element.interact(ctx, src, body, .{
        .click = false,
        .tab = .field,
        .tab_index = options.tab_index,
        .disabled = options.disabled or count == 0,
    });
    const copy_key = if (hit.focused) read_keys(ctx, src, selection, count, options) else false;
    var copy_bytes: [COPY_BYTES_MAX]u8 = undefined;
    const value = selection_text(model, selection.*, &copy_bytes);
    if (copy_key and value != null) try ctx.copy(value.?);
    const copied = try header(ctx, model, value, options);
    var tag_bytes: [112]u8 = undefined;
    const tag = child_tag(&tag_bytes, options.tag, "body");
    const rows: u16 = @intCast(@min(options.visible_rows, @max(1, count)));
    const height = ctx.metrics.control_height(.compact);
    const window = if (options.disabled) blk: {
        _ = try element.box_begin(ctx, body_source(), .{
            .tag = tag,
            .width = .grow,
            .direction = .column,
        });
        break :blk scroll.Window{ .id = body, .first = 0, .end = @min(count, rows) };
    } else try scroll.scroll_list_begin(ctx, body_source(), count, .{
        .tag = tag,
        .rows = rows,
        .row_height = height,
        .reveal = if (selection.*) |selected| selected.active else null,
    });
    defer ctx.close();
    for (window.first..window.end) |index| {
        try draw_line(
            ctx,
            model.lines[index],
            @intCast(index),
            selection,
            height,
            hit.ring,
            options,
        );
    }
    return .{ .first = window.first, .end = window.end, .copied = copied or
        (copy_key and value != null) };
}

fn body_source() SourceLocation {
    return @src();
}

fn read_keys(
    ctx: *Context,
    src: SourceLocation,
    selection: *?Selection,
    count: u32,
    options: Options,
) bool {
    assert(count > 0);
    const events = ctx.frame_events();
    assert(events.len <= ctx.options.events_max);
    var copy = false;
    for (events) |*event| {
        if (event.handled) continue;
        const key = switch (event.data) {
            .key => |value| value,
            else => continue,
        };
        if (key.mods.is_command() and key.code == .codepoint and key.codepoint == 'c') {
            if (selection.* == null) continue;
            copy = true;
        } else if (key.mods.is_none() or key.mods.eql(.{ .shift = true })) {
            const next = if (selection.*) |value| value.active else 0;
            const index = switch (key.code) {
                .up => next -| 1,
                .down => if (selection.* == null) 0 else @min(next + 1, count - 1),
                .page_up => next -| options.visible_rows,
                .page_down => @min(next + options.visible_rows, count - 1),
                .home => 0,
                .end => count - 1,
                .escape => {
                    if (selection.* == null) continue;
                    selection.* = null;
                    ctx.handle(event, src);
                    continue;
                },
                else => continue,
            };
            select_line(selection, index, key.mods.shift);
        } else continue;
        ctx.handle(event, src);
    }
    return copy;
}

fn select_line(selection: *?Selection, index: u32, extend: bool) void {
    if (extend) {
        if (selection.*) |*value| {
            value.active = index;
            return;
        }
    }
    selection.* = .{ .anchor = index, .active = index };
}

fn selection_text(
    model: *const Model,
    selection: ?Selection,
    buffer: *[COPY_BYTES_MAX]u8,
) ?[]const u8 {
    const selected = selection orelse return null;
    assert(selected.last() < model.lines.len);
    const lines = model.lines[selected.first() .. selected.last() + 1];
    assert(lines.len <= LINES_MAX);
    var length: usize = 0;
    for (lines, 0..) |line, index| {
        const separator = @intFromBool(index != 0);
        if (line.text.len > buffer.len - length) return null;
        if (separator > buffer.len - length - line.text.len) return null;
        if (separator != 0) buffer[length] = '\n';
        length += separator;
        @memcpy(buffer[length..][0..line.text.len], line.text);
        length += line.text.len;
    }
    return buffer[0..length];
}

fn header(ctx: *Context, model: *const Model, value: ?[]const u8, options: Options) Error!bool {
    _ = try element.box_begin(ctx, @src(), .{
        .width = .grow,
        .height = .{ .fixed = ctx.metrics.control_height(.compact) },
        .fill = .raised,
        .align_y = .center,
        .gap = .sm,
    });
    defer ctx.close();
    var tag_bytes: [112]u8 = undefined;
    const copied = try clipboard.copy_button(ctx, @src(), value orelse "", .{
        .tag = child_tag(&tag_bytes, options.tag, "copy"),
        .disabled = options.disabled or value == null,
        .tab_index = options.tab_index,
        .label = "Copy selected lines",
    });
    if (model.old_path.len != 0 and !std.mem.eql(u8, model.old_path, model.new_path)) {
        _ = try element.label(ctx, @src(), display_text(model.old_path), .{
            .role = .mono,
            .wrap = .none,
            .color = .muted,
        });
        _ = try element.label(ctx, @src(), "→", .{ .wrap = .none });
    }
    const name = if (model.new_path.len == 0) "Diff" else display_text(model.new_path);
    _ = try element.label(ctx, @src(), name, .{ .role = .mono, .wrap = .none });
    return copied;
}

fn draw_line(
    ctx: *Context,
    line: Line,
    index: u32,
    selection: *?Selection,
    height: f32,
    ring: bool,
    options: Options,
) Error!void {
    const id = try ctx.make_id(@src(), .{ .number = index });
    const hit = try element.interact(ctx, @src(), id, .{
        .tab = null,
        .disabled = options.disabled,
    });
    if (hit.clicked) {
        select_line(selection, index, hit.click_mods.shift);
        ctx.refresh(@src());
    }
    const selected = if (selection.*) |value|
        index >= value.first() and index <= value.last()
    else
        false;
    const focused = ring and if (selection.*) |value| value.active == index else index == 0;
    const fill, const ink, const marker = line_style(line.kind);
    var number_bytes: [10]u8 = undefined;
    const suffix = std.mem.print(&number_bytes, "{d}", .{index}) catch unreachable;
    var tag_bytes: [112]u8 = undefined;
    try element.box_open(ctx, id, .{
        .tag = child_tag(&tag_bytes, options.tag, suffix),
        .semantic = .row,
        .states = .{ .on = selected, .focus = focused, .disabled = options.disabled },
        .width = .grow,
        .height = .{ .fixed = height },
        .align_y = .center,
        .gap = .sm,
        .fill = if (selected) .selection else if (hit.hovered) .hover else fill,
        .border = if (focused and ctx.metrics.unit == .pixel) .focus else .none,
        .border_color = .focus,
        .reserve_border = false,
        .overlay_border = true,
        .clip_x = true,
    });
    defer ctx.close();
    try gutter(ctx, line.old, ink, 0);
    try gutter(ctx, line.new, ink, 1);
    _ = try element.label(ctx, @src(), marker, .{ .role = .mono, .color = ink, .wrap = .none });
    _ = try element.label(ctx, @src(), display_text(line.text), .{ .role = .mono, .wrap = .none });
}

fn line_style(kind: Kind) struct { command.ColorToken, command.ColorToken, []const u8 } {
    return switch (kind) {
        .context => .{ .none, .muted, " " },
        .added => .{ .diff_add, .success, "+" },
        .removed => .{ .diff_remove, .danger, "-" },
    };
}

fn gutter(ctx: *Context, number: ?u32, ink: command.ColorToken, index: u8) Error!void {
    const width = ctx.text_size(.mono, "0000").width;
    _ = try element.box_begin(ctx, @src(), .{
        .key = .{ .number = index },
        .width = .{ .fixed = width },
        .align_x = .end,
        .clip_x = true,
    });
    defer ctx.close();
    if (number) |value| {
        var bytes: [10]u8 = undefined;
        const text = std.mem.print(&bytes, "{d}", .{value}) catch unreachable;
        _ = try element.label(ctx, @src(), text, .{ .role = .mono, .color = ink, .wrap = .none });
    }
}

fn display_text(text: []const u8) []const u8 {
    if (text.len <= LINE_BYTES_MAX) return text;
    var end: usize = LINE_BYTES_MAX;
    for (0..3) |_| {
        if (text[end] & 0xc0 != 0x80) break;
        end -= 1;
    }
    return text[0..end];
}

fn child_tag(buffer: *[112]u8, prefix: []const u8, suffix: []const u8) []const u8 {
    if (prefix.len == 0) return "";
    assert(prefix.len <= 96);
    assert(suffix.len <= 15);
    return std.mem.print(buffer, "{s}.{s}", .{ prefix, suffix }) catch unreachable;
}
