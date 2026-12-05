//! Measured Markdown file preview reusing the shared chat Markdown renderer (`timeline_view.View`).
const MarkdownPreview = @This();
const std = @import("std");
const ymui = @import("ymui");
const ymir_client = @import("ymir_client");
const markdown = @import("markdown.zig");
const timeline_view = @import("timeline_view.zig");
const DiffView = @import("diff_view.zig").DiffView;
const PathCache = @import("PathCache.zig");
const Timeline = ymir_client.timeline.Timeline;
const CodeSpan = ymir_client.timeline.CodeSpan;
const Context = ymui.Context;
const elements = ymui.elements;
const div = elements.div;
const Error = ymui.context.Error;

pub const BYTES_MAX = 128 << 10;
const VISIBLE_LINES_MAX: u16 = 256;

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
doc: ?Timeline = null,
view: timeline_view.View = .{},

pub fn deinit(preview: *MarkdownPreview, gpa: std.mem.Allocator) void {
    if (preview.doc) |*doc| doc.deinit();
    preview.view.deinit(gpa);
    preview.* = undefined;
}

pub fn reset(preview: *MarkdownPreview, mode: Mode) void {
    preview.mode = mode;
    if (preview.doc) |*doc| doc.clear();
    preview.view.reset();
}

pub fn set_source(
    preview: *MarkdownPreview,
    gpa: std.mem.Allocator,
    text: []const u8,
    spans: []const CodeSpan,
) ymir_client.timeline.Error!void {
    if (preview.doc == null) preview.doc = Timeline.init(gpa);
    preview.view.reset();
    try preview.doc.?.set_document(text, spans);
}

pub fn supports(name: []const u8) bool {
    const extension = std.fs.path.extension(name);
    return std.ascii.eqlIgnoreCase(extension, ".md") or
        std.ascii.eqlIgnoreCase(extension, ".markdown");
}

pub fn take_web_url(preview: *MarkdownPreview) ?[:0]const u8 {
    return preview.view.take_web_url();
}

pub fn take_source(preview: *MarkdownPreview) ?markdown.SourceTarget {
    return preview.view.take_source();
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
    if (try ymui.Button.draw(ctx, @src(), action, .{
        .tag = "markdown_mode",
        .variant = .subtle,
        .icon = .eye,
    })) {
        preview.mode = if (source) .rendered else .source;
        ctx.refresh(@src());
    }
    if (source) return false;

    if (preview.doc == null or preview.doc.?.row_count() == 0 and text.len > 0) {
        preview.set_source(gpa, text, spans) catch return error.CommandsFull;
    }
    const doc = &(preview.doc orelse return true);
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
    const line_h = @max(1, ctx.metrics.line);
    const lines: u16 = @intFromFloat(@min(
        @as(f32, @floatFromInt(VISIBLE_LINES_MAX)),
        @max(1, @ceil(view_height / line_h)),
    ));
    timeline_view.draw(&preview.view, gpa, doc, ctx, .{
        .lines = lines,
        .height = view_height,
        .width = view_width,
        .focused = options.focused,
        .open = true,
        .diff = options.diff,
        .paths = options.paths,
        .session = options.session,
        .root = options.root,
        .wrap_lines = options.wrap_lines,
        .has_dialog = options.has_dialog,
        .document = true,
        .document_key = name,
    }) catch |err| switch (err) {
        error.CanvasFull, error.InvalidGeometry, error.OutOfMemory => return error.CommandsFull,
        else => |rest| return rest,
    };
    return true;
}
