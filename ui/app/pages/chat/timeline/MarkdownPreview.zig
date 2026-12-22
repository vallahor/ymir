//! Markdown file preview: Preview / Source toggle and scroll host over `kit.Markdown.Document`.
const MarkdownPreview = @This();
const std = @import("std");
const titan = @import("titan");
const ymir_client = @import("ymir_client");
const markdown = titan.markdown;
const mermaid = @import("mermaid.zig");
const DiffView = @import("../../diff/diff_view.zig").DiffView;
const PathCache = @import("../../../state/PathCache.zig");
const CodeSpan = ymir_client.timeline.CodeSpan;
const HighlightRole = ymir_client.wire.HighlightRole;
const CodeRole = titan.command.CodeRole;
const Context = titan.Context;
const elements = titan.elements;
const div = elements.div;
const Error = titan.context.Error;
const KitMarkdown = titan.Markdown;

pub const BYTES_MAX = 128 << 10;

pub const Mode = enum { rendered, source };

pub const DrawOptions = struct {
    focused: bool = false,
    diff: ?*DiffView = null,
    paths: ?*PathCache = null,
    session: ?[]const u8 = null,
    root: []const u8 = "",
    wrap_lines: bool = false,
    has_dialog: bool = false,
};

mode: Mode = .rendered,
document: KitMarkdown.Document = .{},

pub fn deinit(preview: *MarkdownPreview, gpa: std.mem.Allocator) void {
    preview.document.deinit(gpa);
    preview.* = undefined;
}

pub fn reset(preview: *MarkdownPreview, mode: Mode) void {
    preview.mode = mode;
    preview.document.reset();
}

pub fn set_source(
    preview: *MarkdownPreview,
    gpa: std.mem.Allocator,
    text: []const u8,
    spans: []const CodeSpan,
) std.mem.Allocator.Error!void {
    const converted = try gpa.alloc(KitMarkdown.CodeSpan, spans.len);
    defer gpa.free(converted);
    for (spans, 0..) |span, i| {
        converted[i] = .{
            .start = span.start,
            .len = span.len,
            .role = code_role(span.role),
        };
    }
    try preview.document.set_source(gpa, text, converted);
}

pub fn supports(name: []const u8) bool {
    const extension = std.fs.path.extension(name);
    return std.ascii.eqlIgnoreCase(extension, ".md") or
        std.ascii.eqlIgnoreCase(extension, ".markdown");
}

pub fn take_web_url(preview: *MarkdownPreview) ?[:0]const u8 {
    return preview.document.take_web_url();
}

pub fn take_source(preview: *MarkdownPreview) ?markdown.SourceTarget {
    return preview.document.take_source();
}

/// True when the rendered body replaces the raw source list.
pub fn draw(
    preview: *MarkdownPreview,
    gpa: std.mem.Allocator,
    ctx: *Context,
    name: []const u8,
    text: []const u8,
    spans: []const CodeSpan,
    width: f32,
    options: DrawOptions,
) Error!bool {
    const source = preview.mode == .source;
    const action = if (source) "Preview" else "Source";
    if (try titan.Button.draw(ctx, @src(), action, .{
        .tag = "markdown_mode",
        .variant = .subtle,
        .icon = .eye,
    })) {
        preview.mode = if (source) .rendered else .source;
        ctx.refresh(@src());
    }
    if (source) return false;

    if (!preview.document.has_source() and text.len > 0) {
        preview.set_source(gpa, text, spans) catch return error.CommandsFull;
    }

    const body_id = try ctx.make_id(@src(), .none);
    const box = ctx.box_of(body_id);
    const body_tree = try elements.open(ctx).begin_and_close(ctx, div().with_id(body_id)
        .flex_col().size_full().overflow_hidden());
    defer body_tree.end(ctx);
    const has_box = box != null and box.?.width > 0 and box.?.height > 0;
    const view_width = if (has_box) @max(1, @min(box.?.width, width)) else @max(1, width);
    const view_height = if (has_box)
        @max(ctx.metrics.line, box.?.height)
    else
        @max(ctx.metrics.line, ctx.metrics.size.height);
    if (!has_box) ctx.redo_frame(@src());

    const paths: ?KitMarkdown.PathCheck = if (options.paths) |cache| .{
        .ptr = cache,
        .exists = path_exists,
    } else null;

    preview.document.draw(gpa, ctx, view_width, view_height, .{
        .mode = .document,
        .document_key = name,
        .wheel_area = body_id,
        .focused = options.focused,
        .wrap_lines = options.wrap_lines,
        .has_dialog = options.has_dialog,
        .paths = paths,
        .fence_plugin = .{
            .measure = measure_mermaid,
            .draw = draw_mermaid,
        },
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.CommandsFull,
        else => |rest| return rest,
    };
    return true;
}

fn code_role(role: HighlightRole) CodeRole {
    return switch (role) {
        inline else => |tag| @field(CodeRole, @tagName(tag)),
    };
}

fn path_exists(ptr: *const anyopaque, path: []const u8) bool {
    const cache: *const PathCache = @ptrCast(@alignCast(ptr));
    return cache.abs(path) != null;
}

fn measure_mermaid(ctx: *const Context, language: []const u8, body: []const u8) ?f32 {
    if (!std.ascii.eqlIgnoreCase(language, "mermaid")) return null;
    const size = mermaid.draw(ctx, body, .{}) catch return null;
    return size.height;
}

fn draw_mermaid(
    ctx: *Context,
    _: []const u8,
    body: []const u8,
    width: f32,
    height: f32,
) Error!void {
    const canvas = titan.canvas_begin(ctx, @src(), .{
        .tag = "markdown_diagram",
        .label = "Mermaid diagram",
        .height = .{ .fixed = height },
    }) catch |err| switch (err) {
        error.CanvasFull, error.InvalidGeometry, error.OutOfMemory => return error.CommandsFull,
        else => |rest| return rest,
    };
    defer titan.canvas_end(ctx);
    _ = mermaid.draw(ctx, body, .{ .canvas = canvas, .width = width }) catch |err| switch (err) {
        error.Unsupported, error.InvalidDiagram, error.DiagramTooLarge => unreachable,
        error.CanvasFull, error.InvalidGeometry, error.OutOfMemory => return error.CommandsFull,
        else => |rest| return rest,
    };
}
