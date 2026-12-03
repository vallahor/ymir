//! The measured Markdown preview of one open project file.
const MarkdownPreview = @This();
const std = @import("std");
const ymui = @import("ymui");
const markdown = @import("markdown.zig");
const mermaid = @import("mermaid.zig");
const Context = ymui.Context;
const Error = ymui.context.Error;
const Size = ymui.metrics.Size;

pub const BYTES_MAX = 128 << 10;
pub const LINES_MAX = 512;
const FENCE_LINES_MAX = 128;
const LABEL_BYTES_MAX = 2048;

mode: enum { rendered, source } = .rendered,
source_blocks: std.bit_set.Static(LINES_MAX) = .empty,

pub fn supports(name: []const u8) bool {
    const extension = std.fs.path.extension(name);
    return std.ascii.eqlIgnoreCase(extension, ".md") or
        std.ascii.eqlIgnoreCase(extension, ".markdown");
}

/// True when the rendered body replaces the raw source list.
pub fn draw(
    preview: *MarkdownPreview,
    ctx: *Context,
    name: []const u8,
    text: []const u8,
    width: f32,
) Error!bool {
    const source = preview.mode == .source;
    const action = if (source) "Preview" else "Source";
    if (try ymui.Button.draw(ctx, @src(), action, .{
        .tag = "markdown_mode",
        .variant = .subtle,
        .icon = .eye,
    })) {
        preview.mode = if (source) .rendered else .source;
        ctx.refresh(@src());
    }
    if (source) return false;

    const scale = ctx.metrics.line / 20;
    const fit = try preview.measure(ctx, text, @max(1, width - 8 * scale));
    const view = try ymui.scroll_area.scroll_area_begin(ctx, @src(), .{
        .key = .{ .text = name },
        .tag = "markdown_body",
        .width = .{ .fixed = width },
        .content_size = fit.size,
        .vertical_tag = "markdown_scroll",
    });
    defer ymui.scroll_area.scroll_area_end(ctx);
    const height = if (view.clip) |rect| rect.height else ctx.metrics.size.height;
    var input: Blocks = .{ .lines = .init(text, true) };
    var y: f32 = 0;
    var started = false;
    for (0..fit.count) |index| {
        const block = input.next().?;
        const pitch = fit.pitches[index];
        if (y + pitch > view.offset.y) {
            if (y >= view.offset.y + height) break;
            if (!started and y > 0) try space(ctx, y);
            started = true;
            switch (block) {
                .line => |line| try draw_line(ctx, line, @intCast(index), pitch),
                .fence => |fence| try preview.draw_fence(ctx, fence, .{
                    .index = @intCast(index),
                    .width = fit.size.width,
                    .height = pitch,
                    .diagram = fit.diagrams[index],
                }),
            }
        }
        y += pitch;
    }
    return true;
}

const Layout = struct {
    size: Size,
    pitches: [LINES_MAX]f32 = undefined,
    diagrams: [LINES_MAX]bool = undefined,
    count: u16 = 0,
};

fn measure(
    preview: *const MarkdownPreview,
    ctx: *Context,
    text: []const u8,
    width: f32,
) Error!Layout {
    var fit: Layout = .{ .size = .{ .width = width, .height = 0 } };
    var input: Blocks = .{ .lines = .init(text, true) };
    const scale = ctx.metrics.line / 20;
    for (0..LINES_MAX) |index| {
        const block = input.next() orelse break;
        var is_diagram = false;
        const size: Size = switch (block) {
            .line => |line| measure_line(ctx, line),
            .fence => |fence| fence: {
                const diagram = switch (fence.language) {
                    .mermaid => try measure_diagram(ctx, fence.text),
                    .other => null,
                };
                is_diagram = diagram != null;
                const body = if (!preview.source_blocks.isSet(index)) diagram else null;
                const size = body orelse measure_source(ctx, fence.text);
                break :fence .{
                    .width = size.width + 16 * scale,
                    .height = size.height + 40 * scale,
                };
            },
        };
        fit.pitches[index] = size.height;
        fit.diagrams[index] = is_diagram;
        fit.size.height += size.height;
        fit.size.width = @max(fit.size.width, size.width);
        fit.count += 1;
    }
    return fit;
}

const Content = struct { kind: markdown.Kind, text: []const u8 };
const Language = enum { mermaid, other };
const Fence = struct { language: Language, text: []const u8 };
const Block = union(enum) { line: Content, fence: Fence };
comptime {
    std.debug.assert(@sizeOf(Block) == 4 * @sizeOf(usize));
}

const Blocks = struct {
    lines: markdown.Lines,

    fn next(input: *Blocks) ?Block {
        const line = input.lines.next() orelse return null;
        const bytes = input.lines.bytes(line);
        if (line.kind == .fence and input.lines.in_code) {
            const ticks = std.mem.trimStart(u8, bytes, " \t");
            const info = std.mem.trim(u8, std.mem.trimStart(u8, ticks, "`"), " \t");
            const language = std.meta.stringToEnum(Language, info) orelse .other;
            if (input.lines.closed_fence(FENCE_LINES_MAX)) |fence| {
                const body = input.lines.text[input.lines.position..fence.end];
                input.lines = fence.after;
                return .{ .fence = .{ .language = language, .text = body } };
            }
        }
        const text = markdown.clip_utf8(bytes, LABEL_BYTES_MAX);
        return .{ .line = .{ .kind = line.kind, .text = text } };
    }
};

fn measure_diagram(ctx: *const Context, text: []const u8) Error!?Size {
    return mermaid.draw(ctx, text, .{}) catch |err| switch (err) {
        error.Unsupported, error.InvalidDiagram, error.DiagramTooLarge => return null,
        error.CanvasFull, error.InvalidGeometry, error.OutOfMemory => return error.CommandsFull,
        else => |rest| return rest,
    };
}

const Line = struct { role: ymui.metrics.TextRole, text: []const u8 };

fn display_line(line: Content) Line {
    switch (line.kind) {
        .heading => if (markdown.heading_of(line.text)) |heading| return .{
            .role = switch (heading.level) {
                1 => .h1,
                2 => .h2,
                else => .h3,
            },
            .text = heading.content,
        },
        .quote => return .{ .role = .ui, .text = line.text[2..] },
        .code, .fence, .table_head, .table_body => return .{ .role = .mono, .text = line.text },
        else => {},
    }
    return .{ .role = .ui, .text = line.text };
}

fn measure_line(ctx: *const Context, line: Content) Size {
    const part = display_line(line);
    const size = ctx.text_size(part.role, part.text);
    return .{ .width = size.width + ctx.metrics.line / 2, .height = if (part.text.len == 0)
        ctx.metrics.line / 2
    else
        @max(size.height, ctx.metrics.line) };
}

fn draw_line(ctx: *Context, line: Content, index: u16, height: f32) Error!void {
    const part = display_line(line);
    _ = try ymui.row_begin(ctx, @src(), .{
        .key = .{ .number = index },
        .width = .grow,
        .height = .{ .fixed = height },
        .align_y = .center,
        .padding_x = .xs,
    });
    defer ymui.row_end(ctx);
    _ = try ymui.label(ctx, @src(), part.text, .{
        .role = part.role,
        .wrap = .none,
        .color = if (line.kind == .quote) .muted else .text,
    });
}

fn measure_source(ctx: *const Context, text: []const u8) Size {
    var lines = std.mem.splitScalar(u8, text, '\n');
    var width: f32 = 0;
    var height: f32 = 0;
    while (lines.next()) |line| {
        const clean = markdown.clip_utf8(std.mem.trimEnd(u8, line, "\r"), LABEL_BYTES_MAX);
        width = @max(width, ctx.text_size(.mono, clean).width);
        height += ctx.metrics.line;
    }
    return .{ .width = width, .height = height };
}

const FenceLayout = struct { index: u16, width: f32, height: f32, diagram: bool };

fn draw_fence(preview: *MarkdownPreview, ctx: *Context, fence: Fence, fit: FenceLayout) Error!void {
    const index = fit.index;
    const source = preview.source_blocks.isSet(index);
    const scale = ctx.metrics.line / 20;
    _ = try ymui.column_begin(ctx, @src(), .{
        .key = .{ .number = index },
        .width = .grow,
        .height = .{ .fixed = fit.height },
        .fill = .code,
        .radius = .card,
        .clip_x = true,
        .clip_y = true,
    });
    defer ymui.column_end(ctx);
    _ = try ymui.row_begin(ctx, @src(), .{
        .width = .grow,
        .height = .{ .fixed = 34 * scale },
        .padding_x = .sm,
        .align_y = .center,
    });
    if (fence.language == .mermaid) {
        _ = try ymui.label(ctx, @src(), "mermaid", .{ .role = .small, .color = .muted });
    }
    try ymui.spacer(ctx, @src(), .none);
    if (fit.diagram) {
        const action = if (source) "Show diagram" else "Show diagram source";
        if (try ymui.IconButton.button(ctx, @src(), .eye, .{
            .tag = "diagram_mode",
            .accessible_label = action,
            .tooltip_text = action,
            .on = !source,
        })) {
            preview.source_blocks.toggle(index);
            ctx.refresh(@src());
        }
    }
    ymui.row_end(ctx);
    if (fit.diagram and !source) {
        const canvas = ymui.canvas_begin(ctx, @src(), .{
            .tag = "markdown_diagram",
            .label = "Mermaid diagram",
            .height = .{ .fixed = fit.height -
                40 * scale },
        }) catch |err| switch (err) {
            error.CanvasFull, error.InvalidGeometry, error.OutOfMemory => return error.CommandsFull,
            else => |rest| return rest,
        };
        defer ymui.canvas_end(ctx);
        _ = mermaid.draw(ctx, fence.text, .{ .canvas = canvas, .width = fit.width }) catch |err|
            switch (err) {
                error.Unsupported, error.InvalidDiagram, error.DiagramTooLarge => unreachable,
                error.CanvasFull, error.InvalidGeometry, error.OutOfMemory => {
                    return error.CommandsFull;
                },
                else => |rest| return rest,
            };
    } else {
        var lines = std.mem.splitScalar(u8, fence.text, '\n');
        for (0..FENCE_LINES_MAX) |line| {
            const raw = lines.next() orelse break;
            const clean = markdown.clip_utf8(std.mem.trimEnd(u8, raw, "\r"), LABEL_BYTES_MAX);
            _ = try ymui.label(ctx, @src(), clean, .{
                .key = .{ .number = line },
                .role = .mono,
                .wrap = .none,
            });
        }
    }
}

fn space(ctx: *Context, height: f32) Error!void {
    _ = try ymui.box_begin(ctx, @src(), .{ .height = .{ .fixed = height } });
    ymui.box_end(ctx);
}
