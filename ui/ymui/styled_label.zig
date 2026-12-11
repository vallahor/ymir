//! One paragraph of text with a secondary face, optional match ranges and a masked form.

const std = @import("std");
const command = @import("command.zig");
const component = @import("component.zig");
const context = @import("context.zig");
const element = @import("element.zig");
const ids = @import("id.zig");
const metrics = @import("metrics.zig");
const text_wrap = @import("text_wrap.zig");

const Context = context.Context;
const SourceLocation = std.lang.SourceLocation;
const mask = "•";
const ellipsis = "…";
pub const BYTES_MAX = 512;
pub const RANGES_MAX = 16;
const RUNS_MAX = 2 * RANGES_MAX + 2;
const LINES_MAX = 32;

pub const Error = context.Error || error{ InvalidText, InvalidRange, InvalidWidth, LabelLimit };

/// Byte offsets in the primary and secondary text joined by one space. Ranges may overlap.
pub const Range = struct { start: u32, end: u32 };

pub const Layout = union(enum) {
    fit,
    /// Wrap to this width in the frame's unit.
    wrap: f32,
    /// Show one line, reserving space for an ellipsis if it does not fit.
    truncate: f32,
};

pub const Options = struct {
    key: ids.Key = .none,
    tag: []const u8 = "",
    secondary: []const u8 = "",
    matches: []const Range = &.{},
    /// Show one bullet per scalar, including the space between the two parts.
    /// Do not emit the source text or ranges as render or accessibility data.
    masked: bool = false,
    role: metrics.TextRole = .ui,
    secondary_role: metrics.TextRole = .small,
    secondary_color: command.ColorToken = .muted,
    layout: Layout = .fit,
    alignment: element.Align = .start,
};

const Content = struct {
    bytes: [BYTES_MAX * mask.len]u8 = undefined,
    len: u32 = 0,
    runs: [RUNS_MAX]text_wrap.Run = undefined,
    colors: [RUNS_MAX]command.ColorToken = undefined,
    count: u32 = 0,

    fn text(content: *const Content) []const u8 {
        return content.bytes[0..content.len];
    }

    fn push(
        content: *Content,
        range: Range,
        role: metrics.TextRole,
        color: command.ColorToken,
    ) void {
        std.debug.assert(range.start < range.end);
        std.debug.assert(content.count < RUNS_MAX);
        content.runs[content.count] = .{
            .start = range.start,
            .len = range.end - range.start,
            .role = role,
        };
        content.colors[content.count] = color;
        content.count += 1;
    }
};

/// Draw a styled label. Text must be UTF-8 in one paragraph, not a string with line breaks.
pub fn label(
    ctx: *Context,
    src: SourceLocation,
    primary: []const u8,
    options: Options,
) Error!ids.Id {
    var content: Content = .{};
    try prepare(&content, primary, options);
    var buffer: [LINES_MAX]text_wrap.Piece = undefined;
    var lines: std.ArrayList(text_wrap.Piece) = .initBuffer(&buffer);
    const truncated = try place(ctx, &content, options, &lines);
    const width: element.Sizing = switch (options.layout) {
        .fit => .fit,
        .wrap, .truncate => |fixed| .{ .fixed = fixed },
    };
    const exposed = !options.masked and content.len > 0;
    const id = try component.column_begin(ctx, src, .{
        .key = options.key,
        .tag = options.tag,
        .width = width,
        .semantic = if (exposed) .text else .none,
        .accessible_label = if (exposed) content.text() else "",
        .clip_x = options.layout != .fit,
    });
    defer component.column_end(ctx);
    for (lines.items, 0..) |line, index| {
        _ = try component.row_begin(ctx, @src(), .{
            .key = .{ .number = index },
            .width = .grow,
            .height_min = ctx.label_size(.{ .role = options.role }, " ").height,
            .align_x = options.alignment,
            .align_y = .center,
        });
        defer component.row_end(ctx);
        try draw_line(ctx, &content, line);
        if (truncated) try draw_run(ctx, ellipsis, options.role, .text, RUNS_MAX);
    }
    return id;
}

fn prepare(content: *Content, primary: []const u8, options: Options) Error!void {
    if (primary.len > BYTES_MAX or options.secondary.len > BYTES_MAX) return error.LabelLimit;
    if (options.matches.len > RANGES_MAX) return error.LabelLimit;
    const gap: usize = if (primary.len > 0 and options.secondary.len > 0) 1 else 0;
    const len = primary.len + gap + options.secondary.len;
    if (len > BYTES_MAX) return error.LabelLimit;
    const text = content.bytes[0..len];
    @memcpy(text[0..primary.len], primary);
    if (gap != 0) text[primary.len] = ' ';
    @memcpy(text[primary.len + gap ..], options.secondary);
    if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidText;
    if (std.mem.findAny(u8, text, "\r\n") != null) return error.InvalidText;
    if (options.masked) {
        render_mask(content, text, options.role);
        return;
    }
    content.len = @intCast(len);
    var marked: [BYTES_MAX]bool = @splat(false);
    for (options.matches) |range| {
        if (range.start >= range.end or range.end > len) return error.InvalidRange;
        if (!boundary(text, range.start) or !boundary(text, range.end)) return error.InvalidRange;
        @memset(marked[range.start..range.end], true);
    }
    make_runs(content, marked[0..len], @intCast(primary.len), options);
}

fn render_mask(content: *Content, text: []const u8, role: metrics.TextRole) void {
    // Count before writing: the source and the bullets share the bounded buffer.
    var count: u32 = 0;
    for (text) |byte| {
        if ((byte & 0xc0) != 0x80) count += 1;
    }
    for (0..count) |index| @memcpy(content.bytes[index * mask.len ..][0..mask.len], mask);
    const mask_bytes: u32 = mask.len;
    content.len = count * mask_bytes;
    if (content.len != 0) content.push(.{ .start = 0, .end = content.len }, role, .text);
}

fn boundary(text: []const u8, at: u32) bool {
    std.debug.assert(at <= text.len);
    return at == text.len or (text[at] & 0xc0) != 0x80;
}

fn make_runs(content: *Content, marked: []const bool, split: u32, options: Options) void {
    if (content.len == 0) return;
    std.debug.assert(marked.len == content.len);
    var start: u32 = 0;
    for (1..content.len + 1) |index| {
        const at: u32 = @intCast(index);
        if (at < content.len and at != split and marked[at] == marked[start]) continue;
        const role = if (start < split) options.role else options.secondary_role;
        const color: command.ColorToken = if (marked[start]) .strong else if (start < split)
            .text
        else
            options.secondary_color;
        content.push(.{ .start = start, .end = at }, role, color);
        start = at;
    }
}

fn place(
    ctx: *const Context,
    content: *const Content,
    options: Options,
    lines: *std.ArrayList(text_wrap.Piece),
) Error!bool {
    const runs = content.runs[0..content.count];
    const text = content.text();
    const whole: text_wrap.Piece = .{ .start = 0, .end = content.len };
    switch (options.layout) {
        .fit => lines.appendAssumeCapacity(whole),
        .wrap => |width| {
            if (!(width > 0 and std.math.isFinite(width))) return error.InvalidWidth;
            const measure = ctx.measure orelse return error.InvalidWidth;
            text_wrap.wrap(std.mem.Allocator.failing, measure, text, runs, width, lines) catch
                return error.LabelLimit;
        },
        .truncate => |width| {
            if (!(width > 0 and std.math.isFinite(width))) return error.InvalidWidth;
            const measure = ctx.measure orelse return error.InvalidWidth;
            if (ink_width(ctx, content, whole) <= width) {
                lines.appendAssumeCapacity(whole);
                return false;
            }
            const mark = ctx.text_advance(options.role, ellipsis);
            if (mark > width) return false;
            const budget = width - mark;
            if (budget > 0) {
                const wrapped =
                    text_wrap.wrap(std.mem.Allocator.failing, measure, text, runs, budget, lines);
                wrapped catch |err| switch (err) {
                    // The fixed buffer filled. The first line is already available.
                    error.OutOfMemory => std.debug.assert(lines.items.len != 0),
                };
                const first = lines.items[0];
                lines.shrinkRetainingCapacity(1);
                if (ink_width(ctx, content, first) <= budget) return true;
                lines.shrinkRetainingCapacity(0);
            }
            lines.appendAssumeCapacity(.{ .start = 0, .end = 0 });
            return true;
        },
    }
    return false;
}

fn ink_width(ctx: *const Context, content: *const Content, line: text_wrap.Piece) f32 {
    const text = content.text();
    var width: f32 = 0;
    for (content.runs[0..content.count]) |run| {
        const start = @max(line.start, run.start);
        const end = @min(line.end, run.start + run.len);
        if (start < end) width += ctx.text_advance(run.role, text[start..end]);
    }
    return width;
}

fn draw_line(ctx: *Context, content: *const Content, line: text_wrap.Piece) Error!void {
    const text = content.text();
    for (content.runs[0..content.count], 0..) |run, index| {
        const start = @max(line.start, run.start);
        const end = @min(line.end, run.start + run.len);
        if (start >= end) continue;
        try draw_run(ctx, text[start..end], run.role, content.colors[index], @intCast(index));
    }
}

fn draw_run(
    ctx: *Context,
    bytes: []const u8,
    role: metrics.TextRole,
    color: command.ColorToken,
    index: u32,
) Error!void {
    const id = try ctx.make_id(@src(), .{ .number = index });
    try ctx.text_element(id, bytes, .{
        .text_color = ctx.rgba_of(color),
        .wrap_mode = .none,
    }, .{ .role = role, .color = color, .text_width = .advance });
}
