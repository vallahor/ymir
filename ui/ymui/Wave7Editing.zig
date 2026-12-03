//! The editor and tags input on one gallery page.
const Wave7Editing = @This();
const std = @import("std");
const buttons = @import("buttons.zig");
const component = @import("component.zig");
const SectionHeader = @import("kit/section_header.zig");
const context = @import("context.zig");
const editor = @import("editor.zig");
const element = @import("element.zig");
const tags_input = @import("tags_input.zig");
const TextBuffer = @import("text_input.zig").TextBuffer;

const Context = context.Context;
const Error = context.Error;
const SAMPLE = "fn greet(name: []const u8) void {\n" ++
    "    show(\"Hello\", name);\n}\n\ngreet(\"Mia\");";

initialized: bool = false,
folded: bool = false,
source: [256]u8 = undefined,
source_len: u32 = 0,
query: [32]u8 = undefined,
query_len: u32 = 0,
tags: tags_input.Tags = .empty,
draft: [64]u8 = undefined,
draft_len: u32 = 0,

pub fn draw(page: *Wave7Editing, ctx: *Context) Error!void {
    var source: TextBuffer = .{ .bytes = &page.source, .len = page.source_len };
    var query: TextBuffer = .{ .bytes = &page.query, .len = page.query_len };
    var draft: TextBuffer = .{ .bytes = &page.draft, .len = page.draft_len };
    if (!page.initialized) {
        source.set(SAMPLE) catch unreachable;
        query.set("name") catch unreachable;
        page.tags.add("Design") catch unreachable;
        page.tags.add("Review") catch unreachable;
        page.initialized = true;
    }
    defer {
        page.source_len = source.len;
        page.query_len = query.len;
        page.draft_len = draft.len;
    }
    try SectionHeader.new("Code editor").show(ctx, @src());
    var syntax: [2]editor.CodeSpan = undefined;
    const spans = sample_spans(source.text(), &syntax);
    const fold = sample_fold(source.text());
    if (try buttons.button(ctx, @src(), if (page.folded) "Show body" else "Fold body", .{
        .tag = "editing-fold",
        .size = .medium,
        .disabled = fold == null,
    })) page.folded = !page.folded;
    const folds: []const editor.Fold = if (page.folded and fold != null) &.{fold.?} else &.{};
    const decorations: []const editor.Decoration = if (spans.len == 2) &.{.{
        .range = .{ .start = spans[1].start, .end = spans[1].end },
        .color = .warning,
    }} else &.{};
    _ = editor.editor(ctx, @src(), &source, &query, .{
        .input_tag = "editing-source",
        .search_tag = "editing-query",
        .next_tag = "editing-next",
        .lines = 7,
        .spans = spans,
        .folds = folds,
        .decorations = decorations,
        .width = gallery_width(ctx),
    }) catch |err| switch (err) {
        error.EditorLimit, error.InvalidCodeSpan => unreachable,
        else => |context_error| return context_error,
    };
    try SectionHeader.new("Tags input").show(ctx, @src());
    _ = try tags_input.tags_input(ctx, @src(), &page.tags, &draft, .{
        .input_tag = "editing-tag",
        .remove_tags = &.{ "editing-remove-first", "editing-remove-second" },
        .tone = .accent,
        .width = gallery_width(ctx),
    });
    _ = try element.label(ctx, @src(), "Enter adds a tag. Left moves to the chips.", .{
        .role = .small,
        .color = .muted,
    });
}

fn gallery_width(ctx: *const Context) element.Sizing {
    const available = ctx.metrics.size.width - 2 * ctx.metrics.gap(.md);
    return .{ .fixed = @max(1, @min(available, ctx.metrics.line * 30)) };
}

fn sample_fold(text: []const u8) ?editor.Fold {
    const start = (std.mem.findScalar(u8, text, '\n') orelse return null) + 1;
    const close = std.mem.findPos(u8, text, start, "\n}") orelse return null;
    return .{ .start = @intCast(start), .end = @intCast(close + 1) };
}

fn sample_spans(text: []const u8, spans: *[2]editor.CodeSpan) []const editor.CodeSpan {
    if (!std.mem.startsWith(u8, text, "fn ")) return &.{};
    spans[0] = .{ .start = 0, .end = 2, .role = .keyword };
    const start = std.mem.find(u8, text, "\"Hello\"") orelse return spans[0..1];
    spans[1] = .{ .start = @intCast(start), .end = @intCast(start + 7), .role = .string };
    return spans;
}
