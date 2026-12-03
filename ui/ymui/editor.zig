//! A multiline code editor over caller-owned text. The caller classifies syntax spans.
const std = @import("std");
const Input = @import("input.zig");
const buttons = @import("buttons.zig");
const context = @import("context.zig");
const element = @import("element.zig");
const ids = @import("id.zig");
const InputGroup = @import("input_group.zig");
const text_input = @import("text_input.zig");

const Context = context.Context;
const SourceLocation = std.lang.SourceLocation;
pub const Error = context.Error || error{ EditorLimit, InvalidCodeSpan };
pub const CodeSpan = text_input.CodeLook.Span;
pub const Match = text_input.CodeLook.Range;
pub const Fold = text_input.CodeLook.Range;
pub const Decoration = text_input.CodeLook.Decoration;
pub const BYTES_MAX = 64 * 1024;
pub const LINES_MAX = 64;
pub const QUERY_BYTES_MAX = 128;

pub const Options = struct {
    key: ids.Key = .none,
    tag: []const u8 = "",
    input_tag: []const u8 = "",
    search_tag: []const u8 = "",
    next_tag: []const u8 = "",
    label: []const u8 = "Code editor",
    disabled: bool = false,
    tab_index: u16 = 0,
    width: element.Sizing = .grow,
    lines: u16 = 8,
    line_numbers: bool = true,
    current_line: bool = true,
    spans: []const CodeSpan = &.{},
    /// Collapsed source byte ranges. Each starts at a line start after a visible header
    /// and ends at a line start or EOF. Leave at least one visible line between ranges.
    /// A caret or Find match inside a range reveals it without changing this list.
    folds: []const Fold = &.{},
    /// Non-overlapping UTF-8 byte ranges in source order, independent of syntax spans.
    /// Recompute folds, spans, and decorations after an edit.
    decorations: []const Decoration = &.{},
    undo: ?*text_input.Undo = null,
};

pub const Result = struct {
    input: text_input.InputResult,
    match: ?Match,
};

const SearchState = struct { match: ?Match = null, initialized: bool = false };

/// A non-null query adds a Find field. Enter or Next moves to the next match and wraps.
/// Search does not change the source. Offsets are zero-based UTF-8 byte offsets.
pub fn editor(
    ctx: *Context,
    src: SourceLocation,
    buffer: *text_input.TextBuffer,
    query: ?*text_input.TextBuffer,
    options: Options,
) Error!Result {
    if (buffer.bytes.len > BYTES_MAX) return error.EditorLimit;
    if (options.lines == 0 or options.lines > LINES_MAX) return error.EditorLimit;
    if (query) |field| {
        if (field.bytes.len > QUERY_BYTES_MAX) return error.EditorLimit;
    }
    try validate_spans(buffer.text(), options.spans);
    try validate_folds(buffer.text(), options.folds);
    try validate_decorations(buffer.text(), options.decorations);
    const id = try element.box_begin(ctx, src, .{
        .key = options.key,
        .tag = options.tag,
        .semantic = .group,
        .direction = .column,
        .width = options.width,
        .gap = .sm,
    });
    defer element.box_end(ctx);
    const search = if (!options.disabled and query != null)
        try ctx.state(SearchState, id, 0, .{})
    else
        null;
    if (query) |field| try search_bar(ctx, buffer, field, search, options);
    const input = try Input.new(.none).value(buffer)
        .tag(options.input_tag)
        .label(options.label)
        .role(.mono)
        .multiline(true)
        .lines(options.lines)
        .disabled(options.disabled)
        .tab_index(options.tab_index)
        .min_line_height(ctx.metrics.line)
        .undo(options.undo)
        .code(.{
            .line_numbers = options.line_numbers,
            .current_line = options.current_line,
            .spans = options.spans,
            .folds = options.folds,
            .decorations = options.decorations,
            .match = if (search) |state| state.match else null,
        })
        .show(ctx, @src());
    if (search) |state| {
        if (input.changed) state.match = null;
    }
    if (input.changed) ctx.refresh(src);
    return .{ .input = input, .match = if (search) |state| state.match else null };
}

fn search_bar(
    ctx: *Context,
    buffer: *text_input.TextBuffer,
    query: *text_input.TextBuffer,
    search: ?*SearchState,
    options: Options,
) context.Error!void {
    const query_set = query.caret_to != null;
    _ = try element.box_begin(ctx, @src(), .{ .width = .grow, .gap = .md, .align_y = .center });
    defer element.box_end(ctx);
    const field = try InputGroup.new(.none).value(query).search().tag(options.search_tag)
        .disabled(options.disabled).tab_index(options.tab_index)
        .input(Input.new(.none).placeholder("Find in code")).show(ctx, @src());
    const next = try buttons.button(ctx, @src(), "Next", .{
        .size = .medium,
        .disabled = options.disabled or query.len == 0,
        .tag = options.next_tag,
        .tab_index = options.tab_index,
    });
    const state = search orelse return;
    if (query.len == 0) {
        state.* = .{};
        return;
    }
    const reset = query_set or field.input.changed or !state.initialized;
    if (reset or field.input.submitted or next) {
        const from = if (reset or state.match == null) 0 else state.match.?.end;
        state.match = find_next(buffer.text(), query.text(), from);
        state.initialized = true;
        if (state.match) |match| {
            buffer.caret_to = match.end;
            buffer.undo_kept = true;
        }
    } else if (state.match) |match| {
        const text = buffer.text();
        if (match.end > text.len or !std.mem.eql(u8, text[match.start..match.end], query.text())) {
            state.match = null;
        }
    }
}

fn find_next(text: []const u8, query: []const u8, from: u32) ?Match {
    std.debug.assert(text.len <= BYTES_MAX);
    std.debug.assert(query.len <= QUERY_BYTES_MAX);
    if (query.len == 0 or !std.unicode.utf8ValidateSlice(query)) return null;
    const start = std.mem.findPos(u8, text, @min(from, text.len), query) orelse
        std.mem.find(u8, text, query) orelse return null;
    return .{ .start = @intCast(start), .end = @intCast(start + query.len) };
}

fn validate_spans(text: []const u8, spans: []const CodeSpan) Error!void {
    if (spans.len > text_input.CodeLook.SPANS_MAX) return error.EditorLimit;
    var past: u32 = 0;
    for (spans) |span| {
        if (span.start < past or span.start >= span.end or span.end > text.len) {
            return error.InvalidCodeSpan;
        }
        if (!byte_boundary(text, span.start) or !byte_boundary(text, span.end)) {
            return error.InvalidCodeSpan;
        }
        past = span.end;
    }
}

fn validate_folds(text: []const u8, folds: []const Fold) Error!void {
    if (folds.len > text_input.CodeLook.FOLDS_MAX) return error.EditorLimit;
    var past: u32 = 0;
    for (folds) |fold| {
        if (fold.start <= past or fold.start >= fold.end or fold.end > text.len) {
            return error.InvalidCodeSpan;
        }
        if (text[fold.start - 1] != '\n') return error.InvalidCodeSpan;
        if (fold.end < text.len and text[fold.end - 1] != '\n') return error.InvalidCodeSpan;
        past = fold.end;
    }
}

fn validate_decorations(text: []const u8, decorations: []const Decoration) Error!void {
    if (decorations.len > text_input.CodeLook.DECORATIONS_MAX) return error.EditorLimit;
    var past: u32 = 0;
    for (decorations) |decoration| {
        const range = decoration.range;
        if (range.start < past or range.start >= range.end or range.end > text.len) {
            return error.InvalidCodeSpan;
        }
        if (!byte_boundary(text, range.start) or !byte_boundary(text, range.end)) {
            return error.InvalidCodeSpan;
        }
        past = range.end;
    }
}

fn byte_boundary(text: []const u8, index: u32) bool {
    std.debug.assert(index <= text.len);
    return index == text.len or text[index] & 0xc0 != 0x80;
}
