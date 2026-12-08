//! Multi-line text and code editor on chained elements. Supports wrapping, scrolling, auto-grow,
//! character counter, undo/redo, chips, drop/paste hooks, IME composition, max length, Tab-only
//! focus ring, and code-editor features (line numbers, syntax spans, folds, decorations, and Find).

const Editor = @This();

const std = @import("std");
const command = @import("../command.zig");
const context = @import("../context.zig");
const element_file = @import("../element.zig");
const elements = @import("../elements.zig");
const id_file = @import("../id.zig");
const InputGroup = @import("../input_group.zig");
const metrics = @import("../metrics.zig");
const text_edit = @import("../text_edit.zig");
const tooltip_file = @import("tooltip.zig");
const Button = @import("button.zig");
const TextField = @import("text_field.zig");

const Context = context.Context;
const Error = context.Error;
const Id = id_file.Id;
const Key = id_file.Key;
const SourceLocation = std.lang.SourceLocation;

pub const TextBuffer = TextField.TextBuffer;
pub const Result = TextField.Result;
pub const Undo = TextField.Undo;
pub const WordEditMode = TextField.WordEditMode;
pub const EnterKey = TextField.EnterKey;
pub const EscapeKey = TextField.EscapeKey;
pub const AutoGrow = TextField.AutoGrow;
pub const CharacterCount = TextField.CharacterCount;
pub const CodeLook = TextField.CodeLook;
pub const PasteHook = TextField.PasteHook;
pub const ChipHook = TextField.ChipHook;
pub const DropHook = TextField.DropHook;
pub const FieldOptions = TextField.FieldOptions;
pub const desired_line_count = TextField.desired_line_count;
pub const desired_line_count_with_chips = TextField.desired_line_count_with_chips;

pub const CodeError = context.Error || error{ EditorLimit, InvalidCodeSpan };
pub const CodeSpan = CodeLook.Span;
pub const Match = CodeLook.Range;
pub const Fold = CodeLook.Range;
pub const Decoration = CodeLook.Decoration;
pub const BYTES_MAX = 64 * 1024;
pub const LINES_MAX = 64;
pub const QUERY_BYTES_MAX = 128;

pub const CodeOptions = struct {
    key: Key = .none,
    tag: []const u8 = "",
    input_tag: []const u8 = "",
    search_tag: []const u8 = "",
    next_tag: []const u8 = "",
    label: []const u8 = "Code editor",
    disabled: bool = false,
    tab_index: u16 = 0,
    width: element_file.Sizing = .grow,
    lines: u16 = 8,
    line_numbers: bool = true,
    current_line: bool = true,
    spans: []const CodeSpan = &.{},
    /// Collapsed source byte ranges. Each starts at a line start after a visible header
    /// and ends at a line start or EOF. Leave at least one visible line between ranges.
    folds: []const Fold = &.{},
    /// Non-overlapping UTF-8 byte ranges in source order, independent of syntax spans.
    decorations: []const Decoration = &.{},
    undo: ?*Undo = null,
    max_length: ?u32 = null,
};

pub const CodeResult = struct {
    input: Result,
    match: ?Match,
};

/// The text; `show` and `element` require it. It lives for the frame that draws the editor.
target: ?*TextBuffer = null,
look: FieldOptions = .{ .multiline = true, .lines = 3 },
grow: ?AutoGrow = null,
count: ?CharacterCount = null,

pub fn new(key: Key) Editor {
    return .{ .look = .{ .key = key, .multiline = true, .lines = 3 } };
}

pub fn value(ed: Editor, buffer: *TextBuffer) Editor {
    var next = ed;
    next.target = buffer;
    return next;
}

/// The name of the editor for assistive technology.
pub fn label(ed: Editor, text: []const u8) Editor {
    var next = ed;
    next.look.accessible_label = text;
    return next;
}

pub fn tag(ed: Editor, name: []const u8) Editor {
    var next = ed;
    next.look.tag = name;
    return next;
}

/// A faint text in an empty editor.
pub fn placeholder(ed: Editor, text: []const u8) Editor {
    var next = ed;
    next.look.placeholder = text;
    return next;
}

/// Keep the placeholder while the editor holds the focus.
pub fn placeholder_focused(ed: Editor, flag: bool) Editor {
    var next = ed;
    next.look.placeholder_focused = flag;
    return next;
}

pub fn role(ed: Editor, text_role: metrics.TextRole) Editor {
    var next = ed;
    next.look.role = text_role;
    return next;
}

pub fn type_style(ed: Editor, style: metrics.TypeStyle) Editor {
    var next = ed;
    next.look.type_style = style;
    return next;
}

/// Available text width after insets and the caret. Null keeps hard lines.
pub fn wrap_width(ed: Editor, available: ?f32) Editor {
    var next = ed;
    next.look.wrap_width = available;
    return next;
}

pub fn enter(ed: Editor, enter_key: EnterKey) Editor {
    var next = ed;
    next.look.enter = enter_key;
    return next;
}

pub fn escape(ed: Editor, escape_key: EscapeKey) Editor {
    var next = ed;
    next.look.escape = escape_key;
    return next;
}

/// Up on the first line and Down on the last line stay for the caller.
pub fn history_keys(ed: Editor, flag: bool) Editor {
    var next = ed;
    next.look.history_keys = flag;
    return next;
}

/// Null: the focus follows Tab and the pointer. True takes the focus, false gives it up.
pub fn focus(ed: Editor, wanted: ?bool) Editor {
    var next = ed;
    next.look.focus = wanted;
    return next;
}

/// The lines in view; the view follows the caret.
pub fn lines(ed: Editor, line_count: u16) Editor {
    var next = ed;
    next.look.lines = line_count;
    return next;
}

/// Reserve leading for inline elements taller than the label.
pub fn min_line_height(ed: Editor, line_height: f32) Editor {
    var next = ed;
    next.look.min_line_height = line_height;
    return next;
}

pub fn width(ed: Editor, sizing: element_file.Sizing) Editor {
    var next = ed;
    next.look.width = sizing;
    return next;
}

/// Null sizes the editor from its visible lines.
pub fn height(ed: Editor, sizing: ?element_file.Sizing) Editor {
    var next = ed;
    next.look.height = sizing;
    return next;
}

/// The parent draws the border.
pub fn embedded(ed: Editor, flag: bool) Editor {
    var next = ed;
    next.look.embedded = flag;
    return next;
}

pub fn embedded_padding(ed: Editor, space: metrics.Space) Editor {
    var next = ed;
    next.look.embedded_padding = space;
    return next;
}

pub fn fill(ed: Editor, color: ?command.ColorToken) Editor {
    var next = ed;
    next.look.fill = color;
    return next;
}

pub fn disabled(ed: Editor, flag: bool) Editor {
    var next = ed;
    next.look.disabled = flag;
    return next;
}

/// Allow focus, movement, selection and copy, but not user edits.
pub fn read_only(ed: Editor, flag: bool) Editor {
    var next = ed;
    next.look.read_only = flag;
    return next;
}

/// The value is not valid: the editor shows the invalid border.
pub fn invalid(ed: Editor, flag: bool) Editor {
    var next = ed;
    next.look.invalid = flag;
    return next;
}

/// Maximum number of Unicode code points allowed in the buffer. Null removes the cap.
pub fn max_length(ed: Editor, limit: ?u32) Editor {
    var next = ed;
    next.look.max_length = limit;
    return next;
}

pub fn tab_index(ed: Editor, index: u16) Editor {
    var next = ed;
    next.look.tab_index = index;
    return next;
}

/// The undo steps of the text. A text set from outside (`TextBuffer.caret_to`) clears them.
pub fn undo(ed: Editor, steps: ?*Undo) Editor {
    var next = ed;
    next.look.undo = steps;
    return next;
}

/// Where the word keys step code words (an @mention).
pub fn word_scope(ed: Editor, scope: ?text_edit.WordScope) Editor {
    var next = ed;
    next.look.word_scope = scope;
    return next;
}

/// How word and line editing keys behave (granular sub-word vs OS standard).
pub fn word_edit_mode(ed: Editor, mode: WordEditMode) Editor {
    var next = ed;
    next.look.word_edit_mode = mode;
    return next;
}

/// The atomic tokens: each shows as a chip and a delete takes one whole.
pub fn chips(ed: Editor, tokens: ?text_edit.Chips) Editor {
    var next = ed;
    next.look.chips = tokens;
    return next;
}

pub fn chip_hook(ed: Editor, hook: ?ChipHook) Editor {
    var next = ed;
    next.look.chip_hook = hook;
    return next;
}

pub fn paste_hook(ed: Editor, hook: ?PasteHook) Editor {
    var next = ed;
    next.look.paste_hook = hook;
    return next;
}

pub fn drop_hook(ed: Editor, hook: ?DropHook) Editor {
    var next = ed;
    next.look.drop_hook = hook;
    return next;
}

/// A multiline code editor look with no soft wrap or chips.
pub fn code(ed: Editor, look_of_code: ?CodeLook) Editor {
    var next = ed;
    next.look.code = look_of_code;
    return next;
}

/// Grow automatically from `min_lines` to `max_lines`. Leave `height` null.
pub fn auto_grow(ed: Editor, bounds: AutoGrow) Editor {
    var next = ed;
    next.look.multiline = true;
    next.grow = bounds;
    return next;
}

/// Show a count of code points below the editor. Newlines count as one each.
pub fn counter(ed: Editor, count_mode: CharacterCount) Editor {
    var next = ed;
    next.look.multiline = true;
    next.count = count_mode;
    return next;
}

/// Draw the multi-line editor in this frame.
pub fn show(ed: Editor, ctx: *Context, src: SourceLocation) Error!Result {
    const buffer = ed.target orelse unreachable;
    var options = ed.look;
    options.multiline = true;
    if (ed.grow != null or ed.count != null) {
        return TextField.draw_textarea(ctx, src, buffer, options, ed.grow, ed.count);
    }
    return TextField.draw_field(ctx, src, buffer, options, .{});
}

const Slot = struct {
    buffer_ref: elements.ViewIndex,
    undo_ref: ?elements.ViewIndex,
    ed: Editor,
};

/// The editor as an element of a tree. The element's tag, label, role, type style, size,
/// tab index, disabled flag and tooltip apply.
pub fn element(ed: Editor) elements.Element {
    const buffer = ed.target orelse unreachable;
    const window = elements.active_window();
    const ref = window.add_ref(buffer) orelse return .none;
    const undo_ref = if (ed.look.undo) |steps|
        window.add_ref(steps) orelse return .none
    else
        null;
    var stored = ed;
    stored.target = null;
    stored.look.undo = null;
    const index = window.alloc_slot(Slot, .{
        .buffer_ref = ref,
        .undo_ref = undo_ref,
        .ed = stored,
    }) orelse return .none;
    return elements.widget(.{ .lower = lower, .data = index });
}

fn lower(ctx: *Context, window: *elements.Window, id: Id, node: elements.Element) Error!void {
    const meta = window.meta_of(node);
    const slot = window.get_slot(Slot, window.widget_of(node).data).*;
    var ed = slot.ed.value(window.ref_of(TextBuffer, slot.buffer_ref));
    if (slot.undo_ref) |ref| ed = ed.undo(window.ref_of(Undo, ref));
    const look = &ed.look;
    look.key = .{ .number = @backingInt(id) };
    if (meta.tag.len > 0) look.tag = meta.tag;
    look.accessible_label = if (meta.label.len > 0) meta.label else look.accessible_label orelse "";
    if (meta.role_set) look.role = meta.role;
    if (meta.type_style != .normal) look.type_style = meta.type_style;
    if (meta.width != .fit) look.width = meta.width;
    if (meta.height != .fit) look.height = meta.height;
    look.disabled = look.disabled or meta.disabled;
    if (meta.tab_index != 0) look.tab_index = meta.tab_index;
    const result = try ed.show(ctx, @src());
    if (meta.tooltip_text.len > 0) {
        try tooltip_file.Tooltip.new(result.id)
            .text(meta.tooltip_text)
            .with(meta.tooltip_options)
            .show(ctx);
    }
    if (result.changed and meta.change != .none) {
        try window.queue(meta.change, .{ .changed = true });
    }
    if (result.submitted and meta.submit != .none) {
        try window.queue(meta.submit, .submitted);
    }
}

const SearchState = struct { match: ?Match = null, initialized: bool = false };

/// Draw a validated code editor with an optional Find bar. Enter or Next moves to the next match
/// and wraps. Search does not change the source. Offsets are zero-based UTF-8 byte offsets.
pub fn draw_code(
    ctx: *Context,
    src: SourceLocation,
    buffer: *TextBuffer,
    query: ?*TextBuffer,
    options: CodeOptions,
) CodeError!CodeResult {
    if (buffer.bytes.len > BYTES_MAX) return error.EditorLimit;
    if (options.lines == 0 or options.lines > LINES_MAX) return error.EditorLimit;
    if (query) |field| {
        if (field.bytes.len > QUERY_BYTES_MAX) return error.EditorLimit;
    }
    try validate_spans(buffer.text(), options.spans);
    try validate_folds(buffer.text(), options.folds);
    try validate_decorations(buffer.text(), options.decorations);
    const id = try ctx.make_id(src, options.key);
    var tree = elements.open(ctx);
    defer tree.close();
    var col = try tree.begin(ctx, elements.div()
        .with_id(id)
        .tag(options.tag)
        .semantic(.group)
        .flex_col()
        .w(options.width)
        .gap(.sm));
    defer col.end(ctx);
    const search = if (!options.disabled and query != null)
        try ctx.state(SearchState, id, 0, .{})
    else
        null;
    if (query) |field| try search_bar(ctx, &col, buffer, field, search, options);
    const input = try Editor.new(.none).value(buffer)
        .tag(options.input_tag)
        .label(options.label)
        .role(.mono)
        .lines(options.lines)
        .disabled(options.disabled)
        .tab_index(options.tab_index)
        .min_line_height(ctx.metrics.line)
        .undo(options.undo)
        .max_length(options.max_length)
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
    col: *elements.Tree,
    buffer: *TextBuffer,
    query: *TextBuffer,
    search: ?*SearchState,
    options: CodeOptions,
) context.Error!void {
    const query_set = query.caret_to != null;
    var bar = try col.begin(ctx, elements.div()
        .id("search_bar")
        .w(.grow)
        .gap(.md)
        .items_center());
    defer bar.end(ctx);
    const field = try InputGroup.new(.none).value(query).search().tag(options.search_tag)
        .disabled(options.disabled).tab_index(options.tab_index)
        .input(TextField.new(.none).placeholder("Find in code")).show(ctx, @src());
    const next = try Button.draw(ctx, @src(), "Next", .{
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

fn validate_spans(text: []const u8, spans: []const CodeSpan) CodeError!void {
    if (spans.len > CodeLook.SPANS_MAX) return error.EditorLimit;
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

fn validate_folds(text: []const u8, folds: []const Fold) CodeError!void {
    if (folds.len > CodeLook.FOLDS_MAX) return error.EditorLimit;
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

fn validate_decorations(text: []const u8, decorations: []const Decoration) CodeError!void {
    if (decorations.len > CodeLook.DECORATIONS_MAX) return error.EditorLimit;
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
