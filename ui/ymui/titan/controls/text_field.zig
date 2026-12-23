//! One-line text field on chained elements, plus the shared text-field editing engine used by
//! `Editor`. Supports caret, selection (mouse drag, Shift+arrows, double-click word, triple-click
//! line), clipboard, undo/redo, IME composition (underlined preedit and commit), placeholder,
//! disabled, read-only, invalid border, Tab-only focus ring, password masking, clear button, and
//! max length.

const TextField = @This();

const std = @import("std");
const command = @import("ymui").command;
const context = @import("ymui").context;
const element_file = @import("ymui").element;
const elements = @import("ymui").elements;
const event_file = @import("ymui").event;
const id_file = @import("ymui").id;
const metrics = @import("ymui").metrics;
const scroll = @import("ymui").scroll;
const text_edit = @import("ymui").text_edit;
const text_wrap = @import("ymui").text_wrap;
const tooltip_file = @import("../overlays/tooltip.zig");
const IconButton = @import("icon_button.zig");

const Context = context.Context;
const Error = context.Error;
const Id = id_file.Id;
const Key = id_file.Key;
const Point = metrics.Point;
const SourceLocation = std.lang.SourceLocation;
const Direction = text_edit.Direction;
pub const Undo = text_edit.Undo;
pub const WordEditMode = text_edit.WordEditMode;

const assert = std.debug.assert;

/// The text; `show` and `element` require it. It lives for the frame that draws the field.
target: ?*TextBuffer = null,
look: FieldOptions = .{},

pub fn new(key: Key) TextField {
    return .{ .look = .{ .key = key } };
}

pub fn value(field: TextField, buffer: *TextBuffer) TextField {
    var next = field;
    next.target = buffer;
    return next;
}

/// The name of the field for assistive technology.
pub fn label(field: TextField, text: []const u8) TextField {
    var next = field;
    next.look.accessible_label = text;
    return next;
}

/// Alias for `label`: sets the accessible name for assistive technology.
pub fn accessible_name(field: TextField, text: []const u8) TextField {
    return field.label(text);
}
pub fn tag(field: TextField, name: []const u8) TextField {
    var next = field;
    next.look.tag = name;
    return next;
}

/// A faint text in an empty field.
pub fn placeholder(field: TextField, text: []const u8) TextField {
    var next = field;
    next.look.placeholder = text;
    return next;
}

/// Keep the placeholder while the field holds the focus.
pub fn placeholder_focused(field: TextField, flag: bool) TextField {
    var next = field;
    next.look.placeholder_focused = flag;
    return next;
}

pub fn role(field: TextField, text_role: metrics.TextRole) TextField {
    var next = field;
    next.look.role = text_role;
    return next;
}

pub fn type_style(field: TextField, style: metrics.TypeStyle) TextField {
    var next = field;
    next.look.type_style = style;
    return next;
}

pub fn enter(field: TextField, enter_key: EnterKey) TextField {
    var next = field;
    next.look.enter = enter_key;
    return next;
}

pub fn escape(field: TextField, escape_key: EscapeKey) TextField {
    var next = field;
    next.look.escape = escape_key;
    return next;
}

/// Null: the focus follows Tab and the pointer. True takes the focus, false gives it up.
pub fn focus(field: TextField, wanted: ?bool) TextField {
    var next = field;
    next.look.focus = wanted;
    return next;
}

pub fn width(field: TextField, sizing: element_file.Sizing) TextField {
    var next = field;
    next.look.width = sizing;
    return next;
}

/// Null sizes the field from its visible line.
pub fn height(field: TextField, sizing: ?element_file.Sizing) TextField {
    var next = field;
    next.look.height = sizing;
    return next;
}

/// The parent draws the border.
pub fn embedded(field: TextField, flag: bool) TextField {
    var next = field;
    next.look.embedded = flag;
    return next;
}

pub fn embedded_padding(field: TextField, space: metrics.Space) TextField {
    var next = field;
    next.look.embedded_padding = space;
    return next;
}

pub fn fill(field: TextField, color: ?command.ColorToken) TextField {
    var next = field;
    next.look.fill = color;
    return next;
}

pub fn disabled(field: TextField, flag: bool) TextField {
    var next = field;
    next.look.disabled = flag;
    return next;
}

/// Allow focus, movement, selection and copy, but not user edits.
pub fn read_only(field: TextField, flag: bool) TextField {
    var next = field;
    next.look.read_only = flag;
    return next;
}

/// Password presentation masks each code point with a dot.
pub fn presentation(field: TextField, shown: Presentation) TextField {
    var next = field;
    next.look.presentation = shown;
    return next;
}

/// Show Clear next to a nonempty, editable field.
pub fn clear_button(field: TextField, flag: bool) TextField {
    var next = field;
    next.look.clear_button = flag;
    return next;
}

/// The value is not valid: the field shows the invalid border.
pub fn invalid(field: TextField, flag: bool) TextField {
    var next = field;
    next.look.invalid = flag;
    return next;
}

/// Maximum number of Unicode code points allowed in the buffer. Null removes the cap.
pub fn max_length(field: TextField, limit: ?u32) TextField {
    var next = field;
    next.look.max_length = limit;
    return next;
}

pub fn tab_index(field: TextField, index: u16) TextField {
    var next = field;
    next.look.tab_index = index;
    return next;
}

/// The undo steps of the text. A text set from outside (`TextBuffer.caret_to`) clears them.
pub fn undo(field: TextField, steps: ?*Undo) TextField {
    var next = field;
    next.look.undo = steps;
    return next;
}

/// Where the word keys step code words (an @mention).
pub fn word_scope(field: TextField, scope: ?text_edit.WordScope) TextField {
    var next = field;
    next.look.word_scope = scope;
    return next;
}

/// How word and line editing keys behave (granular sub-word vs OS standard).
pub fn word_edit_mode(field: TextField, mode: WordEditMode) TextField {
    var next = field;
    next.look.word_edit_mode = mode;
    return next;
}

pub fn paste_hook(field: TextField, hook: ?PasteHook) TextField {
    var next = field;
    next.look.paste_hook = hook;
    return next;
}

pub fn drop_hook(field: TextField, hook: ?DropHook) TextField {
    var next = field;
    next.look.drop_hook = hook;
    return next;
}

/// Draw the one-line field in this frame. Tab reaches it and shows the focus ring.
pub fn show(field: TextField, ctx: *Context, src: SourceLocation) Error!Result {
    const buffer = field.target orelse unreachable;
    var options = field.look;
    options.multiline = false;
    options.lines = 1;
    if (options.presentation == .password_with_reveal or options.clear_button) {
        return draw_accessory_field(ctx, src, buffer, options);
    }
    return draw_field(ctx, src, buffer, options, .{});
}

const Slot = struct {
    buffer_ref: elements.ViewIndex,
    undo_ref: ?elements.ViewIndex,
    field: TextField,
};

/// The field as an element of a tree. The element's tag, label, role, type style, size,
/// tab index, disabled flag, invalid flag and tooltip apply.
pub fn element(field: TextField) elements.Element {
    const buffer = field.target orelse unreachable;
    const window = elements.active_window();
    const ref = window.add_ref(buffer) orelse return .none;
    const undo_ref = if (field.look.undo) |steps|
        window.add_ref(steps) orelse return .none
    else
        null;
    var stored = field;
    stored.target = null;
    stored.look.undo = null;
    const index = window.alloc_slot(Slot, .{
        .buffer_ref = ref,
        .undo_ref = undo_ref,
        .field = stored,
    }) orelse return .none;
    return elements.widget(.{ .lower = lower, .data = index });
}

fn lower(ctx: *Context, window: *elements.Window, id: Id, node: elements.Element) Error!void {
    const meta = window.meta_of(node);
    const slot = window.get_slot(Slot, window.widget_of(node).data).*;
    var field = slot.field.value(window.ref_of(TextBuffer, slot.buffer_ref));
    if (slot.undo_ref) |ref| field = field.undo(window.ref_of(Undo, ref));
    const look = &field.look;
    look.key = .{ .number = @backingInt(id) };
    if (meta.tag.len > 0) look.tag = meta.tag;
    if (meta.label.len > 0) look.accessible_label = meta.label;
    if (meta.role_set) look.role = meta.role;
    if (meta.type_style != .normal) look.type_style = meta.type_style;
    if (meta.height != .fit) look.height = meta.height;
    look.disabled = look.disabled or meta.disabled;
    if (meta.tab_index != 0) look.tab_index = meta.tab_index;
    const result = try field.show(ctx, @src());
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

/// The text of an input: the caller's bytes, a fixed capacity.
pub const TextBuffer = struct {
    bytes: []u8,
    len: u32 = 0,
    /// Leading bytes known to come from typing. A paste cannot extend this prefix.
    typed_prefix: u32 = 0,
    /// A caret the caller set with the text: the input moves its caret there (and drops its
    /// selection unless `anchor_to` is also set) in its next frame. `set` puts it at the end.
    caret_to: ?u32 = null,
    /// Optional selection anchor set alongside `caret_to`.
    anchor_to: ?u32 = null,
    /// The caller recorded its change of the text as an undo step: with `caret_to` the undo
    /// steps stay.
    undo_kept: bool = false,
    /// Monotonic counter incremented on every buffer mutation to avoid redundant chip syncs.
    version: u64 = 0,
    /// An insert had more bytes than the space that was left: its end was cut.
    cut: bool = false,

    pub fn init(bytes: []u8) TextBuffer {
        assert(bytes.len <= std.math.maxInt(u32));
        return .{ .bytes = bytes };
    }

    pub fn text(buffer: *const TextBuffer) []const u8 {
        return buffer.bytes[0..buffer.len];
    }

    pub fn set(buffer: *TextBuffer, src_bytes: []const u8) error{NoSpaceLeft}!void {
        if (src_bytes.len > buffer.bytes.len) return error.NoSpaceLeft;
        @memcpy(buffer.bytes[0..src_bytes.len], src_bytes);
        buffer.len = @intCast(src_bytes.len);
        buffer.caret_to = buffer.len;
        buffer.typed_prefix = 0;
        buffer.version +%= 1;
    }

    /// Replaces the bytes from `start` to `end` with `value`, cut at a codepoint boundary to
    /// the space that is left. Returns the bytes that went in.
    pub fn replace(buffer: *TextBuffer, start: u32, end: u32, src_bytes: []const u8) u32 {
        return buffer.replace_from(start, end, src_bytes, .external);
    }

    const Origin = enum { typing, external };

    fn replace_from(
        buffer: *TextBuffer,
        start: u32,
        end: u32,
        src_bytes: []const u8,
        origin: Origin,
    ) u32 {
        assert(start <= end);
        assert(end <= buffer.len);
        const room = buffer.bytes.len - (buffer.len - (end - start));
        const fit = fit_codepoints(src_bytes, room);
        if (fit < src_bytes.len) buffer.cut = true;
        const tail_len = buffer.len - end;
        const new_end = start + fit;
        @memmove(buffer.bytes[new_end..][0..tail_len], buffer.bytes[end..][0..tail_len]);
        @memcpy(buffer.bytes[start..][0..fit], src_bytes[0..fit]);
        buffer.len = new_end + tail_len;
        if (start <= buffer.typed_prefix) {
            const tail = buffer.typed_prefix -| end;
            buffer.typed_prefix = if (origin == .typing or fit == 0) new_end + tail else start;
        }
        assert(buffer.typed_prefix <= buffer.len);
        buffer.version +%= 1;
        return fit;
    }

    fn snapshot(buffer: *const TextBuffer, caret: u32, anchor: u32) Undo.Restore {
        return .{
            .text = buffer.text(),
            .caret = caret,
            .anchor = anchor,
            .typed_prefix = buffer.typed_prefix,
        };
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

const previous_boundary = text_edit.previous_boundary;
const next_boundary = text_edit.next_boundary;
const line_start = text_edit.line_start;
const line_end = text_edit.line_end;

fn line_index(bytes: []const u8, at: u32) u32 {
    return @intCast(std.mem.count(u8, bytes[0..at], "\n"));
}

/// A view of the original bytes. Soft breaks never enter the edit or undo buffer.
const Rows = struct {
    start: u32 = 0,
    hard_end: u32 = 0,
    finished: bool = false,
    folded_after: bool = false,
    fold_index: u32 = 0,
    view: FoldView = .{},
    chips: ?text_edit.Chips = null,
    chip_hook: ?ChipHook = null,
    caret: u32 = 0,
    chip_cursor: ChipCursor = .{},

    fn init(text: []const u8) Rows {
        return .{ .hard_end = line_end(text, 0) };
    }

    fn projected(text: []const u8, options: FieldOptions, caret: u32) Rows {
        var rows = Rows.init(text);
        rows.chips = options.chips;
        rows.chip_hook = options.chip_hook;
        rows.caret = caret;
        if (options.code) |code| {
            rows.view = .{ .folds = code.folds, .match = code.match, .caret = caret };
        }
        return rows;
    }

    fn next(
        rows: *Rows,
        ctx: *const Context,
        text: []const u8,
        text_role: metrics.TextRole,
        max_w: ?f32,
    ) ?text_wrap.Piece {
        if (rows.finished) return null;
        const start = rows.start;
        rows.folded_after = false;
        const end = if (max_w) |w|
            soft_end(
                ctx,
                text,
                text_role,
                start,
                rows.hard_end,
                w,
                rows.chips,
                rows.chip_hook,
                rows.caret,
                &rows.chip_cursor,
            )
        else
            rows.hard_end;
        if (end < rows.hard_end) {
            rows.start = end;
        } else if (end < text.len) {
            rows.start = end + 1;
            rows.skip_fold(text);
            rows.hard_end = line_end(text, rows.start);
        } else rows.finished = true;
        return .{ .start = start, .end = end };
    }

    fn skip_fold(rows: *Rows, text: []const u8) void {
        if (rows.fold_index == rows.view.folds.len) return;
        const fold = rows.view.folds[rows.fold_index];
        if (rows.start != fold.start) return;
        rows.fold_index += 1;
        if (rows.view.reveals(text, fold)) return;
        rows.start = fold.end;
        rows.folded_after = true;
        if (fold.end == text.len) rows.finished = text[fold.end - 1] != '\n';
    }
};

const FoldView = struct {
    folds: []const CodeLook.Range = &.{},
    match: ?CodeLook.Range = null,
    caret: u32 = 0,

    fn reveals(view: FoldView, text: []const u8, fold: CodeLook.Range) bool {
        if (view.caret >= fold.start) {
            if (view.caret < fold.end) return true;
            if (view.caret == fold.end and fold.end == text.len) {
                if (text[fold.end - 1] != '\n') return true;
            }
        }
        if (view.match) |match| return match.start < fold.end and match.end > fold.start;
        return false;
    }
};

/// A positive subpixel cut advances past one measured grapheme, including its zero-width
/// suffix. ASCII before ASCII cannot join; it needs no renderer call.
fn grapheme_after(
    ctx: *const Context,
    text_role: metrics.TextRole,
    text: []const u8,
    at: u32,
    end: u32,
) u32 {
    assert(at < end);
    if (text[at] < 0x80 and (at + 1 == end or text[at + 1] < 0x80)) return at + 1;
    return at + text_wrap.cut_start(ctx.measure.?, text_role, text[at..end], 1e-9);
}

/// Keep whitespace editable (unlike display-only wrapping). Break after the last fitting
/// separator, or between renderer graphemes in a word wider than the field.
/// Forward cursor for atomic and visual chip lookups across monotonically advancing rows.
/// Falls back cleanly when a word-wrap break rewinds `from` before `queried_from`.
const ChipCursor = struct {
    atomic_known: bool = false,
    atomic_from: u32 = 0,
    atomic: ?text_edit.Range = null,
    visual_known: bool = false,
    visual_from: u32 = 0,
    visual: ?text_edit.Range = null,

    fn peek_atomic(
        cursor: *ChipCursor,
        chips: ?text_edit.Chips,
        text: []const u8,
        from: u32,
    ) ?text_edit.Range {
        const c = chips orelse return null;
        if (cursor.atomic_known and from >= cursor.atomic_from) {
            const chip = cursor.atomic orelse return null;
            if (chip.start >= from) return chip;
        }
        cursor.atomic = c.next(text, from);
        cursor.atomic_from = from;
        cursor.atomic_known = true;
        return cursor.atomic;
    }

    fn peek_visual(
        cursor: *ChipCursor,
        hook: ?ChipHook,
        text: []const u8,
        from: u32,
        caret: u32,
    ) ?text_edit.Range {
        const h = hook orelse return null;
        const find_fn = h.find orelse return null;
        if (cursor.visual_known and from >= cursor.visual_from) {
            const chip = cursor.visual orelse return null;
            if (chip.start >= from) return chip;
        }
        cursor.visual = find_fn(h.context, text, from, caret);
        cursor.visual_from = from;
        cursor.visual_known = true;
        return cursor.visual;
    }

    fn peek(
        cursor: *ChipCursor,
        chips: ?text_edit.Chips,
        hook: ?ChipHook,
        text: []const u8,
        from: u32,
        caret: u32,
    ) ?text_edit.Range {
        return earliest_chip(
            cursor.peek_atomic(chips, text, from),
            cursor.peek_visual(hook, text, from, caret),
        );
    }
};

fn earliest_chip(a_opt: ?text_edit.Range, b_opt: ?text_edit.Range) ?text_edit.Range {
    const a = a_opt orelse return b_opt;
    const b = b_opt orelse return a;
    if (a.start != b.start) return if (a.start < b.start) a else b;
    return if (a.end >= b.end) a else b;
}

fn soft_end(
    ctx: *const Context,
    text: []const u8,
    text_role: metrics.TextRole,
    start: u32,
    end: u32,
    max_w: f32,
    chips: ?text_edit.Chips,
    hook: ?ChipHook,
    caret: u32,
    cursor: *ChipCursor,
) u32 {
    const custom_w = hook != null and hook.?.width != null;
    const first_atomic = if (custom_w) cursor.peek_atomic(chips, text, start) else null;
    const first_visual = if (custom_w) cursor.peek_visual(hook, text, start, caret) else null;
    const first_chip = earliest_chip(first_atomic, first_visual);
    const line_has_chip = first_chip != null and first_chip.?.start < end;
    const span_chips = if (first_atomic != null and first_atomic.?.start < end) chips else null;
    var at = start;
    var word = start;
    while (at < end) {
        var next = grapheme_after(ctx, text_role, text, at, end);
        if (line_has_chip) {
            if (cursor.peek(span_chips, hook, text, at, caret)) |chip| {
                if (chip.start == at and chip.end <= end) next = chip.end;
            }
        }
        const used = if (line_has_chip and next > first_chip.?.start)
            span_width(ctx, text_role, text, start, next, false, span_chips, hook, caret)
        else
            ctx.text_size(text_role, text[start..next]).width;
        if (used > max_w) {
            if (at == start) return next;
            // The spaces after the last glyph that fits stay on its line; the next line
            // starts at the next word (reference: src/ui/widgets.odin:107-109, next_line).
            if (text[at] == ' ' or text[at] == '\t') {
                var after = next;
                while (after < end and (text[after] == ' ' or text[after] == '\t')) after += 1;
                return after;
            }
            return if (word > start) word else at;
        }
        if (text[at] == ' ' or text[at] == '\t') word = next;
        at = next;
    }
    return end;
}

/// Counts at most `lines_max` visual rows without allocating or changing the input state.
pub fn desired_line_count(
    ctx: *const Context,
    text: []const u8,
    text_role: metrics.TextRole,
    wrap_w: f32,
    lines_max: u16,
) u16 {
    return desired_line_count_with_chips(ctx, text, text_role, wrap_w, lines_max, null, null, 0);
}

/// Counts at most `lines_max` visual rows using atomic and visual chip widths.
pub fn desired_line_count_with_chips(
    ctx: *const Context,
    text: []const u8,
    text_role: metrics.TextRole,
    wrap_w: f32,
    lines_max: u16,
    chips: ?text_edit.Chips,
    chip_hook: ?ChipHook,
    caret: u32,
) u16 {
    if (lines_max <= 1) return lines_max;
    var rows = Rows.init(text);
    rows.chips = chips;
    rows.chip_hook = chip_hook;
    rows.caret = caret;
    var count: u16 = 1;
    while (count < lines_max) : (count += 1) {
        _ = rows.next(ctx, text, text_role, wrap_w);
        if (rows.finished) break;
    }
    return count;
}

const Located = struct {
    index: u32,
    piece: text_wrap.Piece,
    remaining: Rows,
};

fn locate(ctx: *Context, text: []const u8, edit: Edit, options: FieldOptions) Located {
    var rows = Rows.projected(text, options, edit.caret);
    var index: u32 = 0;
    while (rows.next(ctx, text, options.role, options.wrap_width)) |piece| : (index += 1) {
        if (rows.finished or edit.caret < rows.start or
            (edit.trailing and edit.caret == piece.end)) return .{
            .index = index,
            .piece = piece,
            .remaining = rows,
        };
    }
    unreachable;
}

fn row_at(
    ctx: *Context,
    text: []const u8,
    options: FieldOptions,
    caret: u32,
    wanted: u32,
) text_wrap.Piece {
    var rows = Rows.projected(text, options, caret);
    var index: u32 = 0;
    while (rows.next(ctx, text, options.role, options.wrap_width)) |piece| : (index += 1) {
        if (index == wanted or rows.finished) return piece;
    }
    unreachable;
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
    /// At a soft break, show the caret on the preceding row after a pointer hit.
    trailing: bool = false,
    /// Pointer events refer to the layout from the preceding frame.
    previous_wrap_width: ?f32 = null,
    previous_masked: bool = false,
    /// The first line in view (many lines).
    top_line: u32 = 0,
    /// Sub-line wheel remainder for smooth trackpad/mouse scrolling in multiline editors.
    wheel_rem: f32 = 0,
    /// Pointer grab offset inside the vertical scrollbar thumb.
    vbar_grab: f32 = 0,
    /// Previous frame's total visual line count and visible line count (for pre-input thumb drag).
    previous_total_lines: u32 = 0,
    previous_lines: u16 = 0,
    /// One line in cells: the first byte in view, on a codepoint edge of the caret's line.
    first: u32 = 0,
    /// One line: the distance the viewport moves to keep the caret in the box.
    scroll_x: f32 = 0,
    fn selection(edit: Edit) struct { u32, u32 } {
        return .{ @min(edit.caret, edit.anchor), @max(edit.caret, edit.anchor) };
    }

    fn selected(edit: Edit) bool {
        return edit.caret != edit.anchor;
    }

    fn move(edit: *Edit, at: u32, extend: bool) void {
        edit.caret = at;
        edit.trailing = false;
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

pub const Presentation = enum(u8) {
    plain,
    /// Hide the value. Password fields do not copy or cut, even when revealed.
    password,
    password_with_reveal,
};

pub const EscapeKey = enum(u8) { deselect, clear };

/// Resolves the accessible name for a text field, falling back cleanly when no placeholder exists.
pub fn resolved_accessible_name(
    ctx: *const Context,
    options: FieldOptions,
    masked: bool,
) []const u8 {
    if (options.accessible_label) |explicit| {
        if (explicit.len > 0) return explicit;
    }
    if (options.placeholder.len > 0) return options.placeholder;
    const row_title = ctx.settings_row_title();
    if (row_title.len > 0) return row_title;
    if (masked) return "Password";
    if (options.multiline) return "Text area";
    return "Text field";
}

pub const FieldOptions = struct {
    accessible_label: ?[]const u8 = null,
    key: Key = .none,
    tag: []const u8 = "",
    role: metrics.TextRole = .ui,
    type_style: metrics.TypeStyle = .normal,
    /// Many lines: Enter types a new line. One line: Enter submits, and a paste puts spaces for
    /// its new lines.
    multiline: bool = false,
    /// Available text width after insets and the caret. Null keeps hard lines.
    wrap_width: ?f32 = null,
    enter: EnterKey = .new_line,
    escape: EscapeKey = .deselect,
    /// Many lines: Up on the first line and Down on the last line stay for the caller, which
    /// steps a history with them.
    history_keys: bool = false,
    /// Null: the focus follows Tab and the pointer. True: the input takes the focus in this
    /// frame; false: it gives the focus up. A screen with its own focus model sets it.
    focus: ?bool = null,
    /// The lines in view (many lines); the view follows the caret.
    lines: u16 = 1,
    /// Reserve leading for inline elements taller than the label.
    min_line_height: f32 = 0,
    width: element_file.Sizing = .grow,
    /// Null sizes the field from its visible lines; a container can supply the height.
    height: ?element_file.Sizing = null,
    embedded_padding: metrics.Space = .none,
    /// The parent draws the border.
    embedded: bool = false,
    placeholder: []const u8 = "",
    placeholder_focused: bool = false,
    fill: ?command.ColorToken = null,
    disabled: bool = false,
    /// Allow focus, movement, selection and copy, but not user edits.
    read_only: bool = false,
    /// Password presentation applies to a single line without chips.
    presentation: Presentation = .plain,
    /// Show Clear next to a nonempty, editable single line.
    clear_button: bool = false,
    /// The value is not valid: the field shows the invalid look (a form field's error).
    invalid: bool = false,
    tab_index: u16 = 0,
    /// The undo steps of the text (Ctrl or Super with Z, and with Shift for redo). Null: no
    /// undo. A text set from outside (`TextBuffer.caret_to`) clears them.
    undo: ?*Undo = null,
    /// Where the word keys step code words (an @mention).
    word_scope: ?text_edit.WordScope = null,
    /// How word and line editing keys behave (granular sub-word vs OS standard).
    word_edit_mode: WordEditMode = .default,
    /// The atomic tokens: each shows as a chip, a delete takes one whole, and the caret does not
    /// stop inside one.
    chips: ?text_edit.Chips = null,
    chip_hook: ?ChipHook = null,
    paste_hook: ?PasteHook = null,
    drop_hook: ?DropHook = null,
    /// Optional presentation for a multiline code field with no soft wrap or chips.
    max_length: ?u32 = null,
    code: ?CodeLook = null,
};

pub const CodeLook = struct {
    pub const Span = struct { start: u32, end: u32, role: command.CodeRole };
    pub const Range = struct { start: u32, end: u32 };
    pub const Decoration = struct { range: Range, color: command.ColorToken = .warning };
    pub const SPANS_MAX = 512;
    pub const FOLDS_MAX = 128;
    pub const DECORATIONS_MAX = 128;

    line_numbers: bool = true,
    current_line: bool = true,
    /// Ordered byte ranges with non-overlapping UTF-8 boundaries.
    spans: []const Span = &.{},
    match: ?Range = null,
    /// Validated by the editor; ordered whole lines with a visible header before each range.
    folds: []const Range = &.{},
    decorations: []const Decoration = &.{},
};

fn unfolded(options: FieldOptions) FieldOptions {
    var visible = options;
    if (visible.code) |*code| code.folds = &.{};
    return visible;
}

fn has_folds(options: FieldOptions) bool {
    const code = options.code orelse return false;
    return code.folds.len > 0;
}

/// The caller's look at a paste before it goes in: the text that goes in its place (a chip), or
/// null for the pasted text itself.
pub const PasteHook = struct {
    context: *anyopaque,
    function: *const fn (context: *anyopaque, pasted: []const u8) ?[]const u8,
};

/// Draws a complete token in place of the default chip when it returns true.
/// Optional `find` surfaces inline reference chips without altering the edit buffer; optional
/// `width` reports a chip's drawn visual advance for caret, wrap and hit-test alignment.
pub const ChipHook = struct {
    context: *anyopaque,
    draw: *const fn (*anyopaque, *Context, []const u8, Id, u32, metrics.LabelType) Error!bool,
    find: ?*const fn (*anyopaque, []const u8, u32, u32) ?text_edit.Range = null,
    width: ?*const fn (*anyopaque, *const Context, metrics.TextRole, []const u8) f32 = null,
    sync: ?*const fn (*anyopaque, []const u8) void = null,
};

fn sync_visual_chips(
    hook: ?ChipHook,
    text: []const u8,
    version: u64,
    synced_version: *?u64,
) void {
    if (synced_version.* == version) return;
    const h = hook orelse return;
    const sync_fn = h.sync orelse return;
    sync_fn(h.context, text);
    synced_version.* = version;
}

/// During this call the owner formats a matched path for insertion at the current caret.
/// Null refuses the drop. The supplied scratch never aliases the text being edited.
pub const DropHook = struct {
    target_id: Id,
    context: *anyopaque,
    format: *const fn (*anyopaque, event_file.Drop.Source, []const u8, []const u8, u32) ?[]const u8,
};

pub const Result = struct {
    /// Events before this index belonged to a different draft. Replacing the full selection
    /// or changing the leading byte starts a new prefixed draft, even within one input batch.
    prefix_since: u32 = 0,
    id: Id = .none,
    anchor: u32 = 0,
    /// The text changed in this frame.
    changed: bool = false,
    /// Enter on one line, or Enter with `enter = .submit`.
    submitted: bool = false,
    /// The field holds the focus after this frame's events (a press may give it).
    focused: bool = false,
    /// The caret after this frame's events.
    caret: u32 = 0,

    pub const Change = union(enum) { select_all, replace_selection: []const u8, clear };

    /// Apply a field command before leaving the frame that drew this field. Do not keep a
    /// second selection in the menu. A replacement either fits in full or leaves the text alone.
    pub fn apply(
        result: *Result,
        ctx: *Context,
        buffer: *TextBuffer,
        options: FieldOptions,
        change: Change,
    ) Error!void {
        assert(result.focused);
        const edit = try ctx.state(Edit, result.id, 0, .{});
        assert(edit.anchor == result.anchor);
        assert(edit.caret == result.caret);
        switch (change) {
            .select_all => {
                edit.anchor = 0;
                edit.move(buffer.len, true);
                moved(options);
            },
            .clear, .replace_selection => {
                if (options.read_only or options.disabled) return;
                const from, const to = edit.selection();
                const start = if (change == .clear) 0 else from;
                const end = if (change == .clear) buffer.len else to;
                const bytes = if (change == .clear) "" else change.replace_selection;
                if (buffer.bytes.len - (buffer.len - (end - start)) < bytes.len) return;
                if (remaining_codepoints(buffer, start, end, options.max_length)) |cap| {
                    if (codepoints(bytes) > cap) return;
                }
                const first: ?u8 = if (buffer.len > 0) buffer.bytes[0] else null;
                const full_selection = start == 0 and end == buffer.len;
                record(ctx, buffer, edit, options, .step, true);
                edit.anchor = start;
                edit.caret = end;
                _ = insert(buffer, edit, bytes, options.max_length);
                const next: ?u8 = if (buffer.len > 0) buffer.bytes[0] else null;
                if (first != next or full_selection) {
                    result.prefix_since = @intCast(ctx.frame_events().len);
                }
                result.changed = true;
            },
        }
        result.anchor = edit.anchor;
        result.caret = edit.caret;
    }
};

pub const AutoGrow = struct {
    min_lines: u16 = 1,
    max_lines: u16,
};

pub const CharacterCount = union(enum) {
    total,
    /// A display limit, not an edit or paste limit. The count turns red above it.
    limit: u32,
};

const Accessory = enum { reveal, clear };

pub const FieldFrame = struct {
    grow: ?AutoGrow = null,
    hit: ?element_file.Interaction = null,
    revealed: bool = false,
    clear: bool = false,
};

fn accessory_hit(
    ctx: *Context,
    action: Accessory,
    options: FieldOptions,
) Error!element_file.Interaction {
    const id = try ctx.make_id(@src(), .{ .number = @backingInt(action) });
    return element_file.interact(ctx, @src(), id, .{
        .tab_index = options.tab_index,
        .disabled = options.disabled,
    });
}

fn draw_accessory_field(
    ctx: *Context,
    src: SourceLocation,
    buffer: *TextBuffer,
    options: FieldOptions,
) Error!Result {
    assert(!options.multiline);
    const row_id = try ctx.make_id(src, options.key);
    var tree = elements.open(ctx);
    defer tree.close();
    var row = try tree.begin(ctx, elements.div()
        .with_id(row_id)
        .w(options.width)
        .gap(.xs)
        .items_center());
    defer row.end(ctx);
    var field = options;
    field.key = .none;
    if (options.width != .fit) field.width = .grow;
    var hit = try input_hit(ctx, src, field);
    const reveal = options.presentation == .password_with_reveal;
    const shown = try ctx.state(bool, row_id, 0, false);
    const reveal_hit = if (reveal) try accessory_hit(ctx, .reveal, options) else null;
    if (reveal_hit) |action| {
        if (action.fired()) shown.* = !shown.*;
    }
    if (options.disabled or !reveal) shown.* = false;
    const clear_hit = if (options.clear_button and !options.read_only and buffer.len > 0)
        try accessory_hit(ctx, .clear, options)
    else
        null;
    const cleared = if (clear_hit) |action| action.fired() else false;
    if (cleared) ctx.focus = hit.id;
    hit.focused = !options.disabled and ctx.focus == hit.id;
    const result = try draw_field(ctx, src, buffer, field, .{
        .hit = hit,
        .revealed = shown.*,
        .clear = cleared,
    });
    if (reveal_hit) |action| {
        const text_label = if (shown.*) "Hide password" else "Show password";
        _ = try IconButton.button(ctx, @src(), if (shown.*) .eye_off else .eye, .{
            .tag = "input_reveal",
            .accessible_label = text_label,
            .tooltip_text = text_label,
            .variant = .secondary,
            .size = .medium,
            .disabled = options.disabled,
            .interaction = action,
        });
    }
    if (clear_hit) |action| {
        if (buffer.len > 0) {
            _ = try IconButton.button(ctx, @src(), .close, .{
                .tag = "input_clear",
                .accessible_label = "Clear text",
                .tooltip_text = "Clear text",
                .variant = .secondary,
                .size = .medium,
                .disabled = options.disabled,
                .interaction = action,
            });
        } else ctx.refresh(src);
    } else if (options.clear_button and !options.read_only and result.changed) ctx.refresh(src);
    return result;
}

/// Shared multiline text-area entry used by `Editor` when `auto_grow` or `counter` is set.
pub fn draw_textarea(
    ctx: *Context,
    src: SourceLocation,
    buffer: *TextBuffer,
    options: FieldOptions,
    grow: ?AutoGrow,
    count: ?CharacterCount,
) Error!Result {
    var input = options;
    input.multiline = true;
    if (grow) |bounds| {
        assert(bounds.min_lines > 0);
        assert(bounds.min_lines <= bounds.max_lines);
        assert(input.height == null);
    }
    const counter = count orelse
        return draw_field(ctx, src, buffer, input, .{ .grow = grow });
    const wrap_id = try ctx.make_id(src, input.key);
    var tree = elements.open(ctx);
    defer tree.close();
    var col = try tree.begin(ctx, elements.div()
        .with_id(wrap_id)
        .flex_col()
        .w(input.width));
    defer col.end(ctx);
    if (input.width != .fit) input.width = .grow;
    const result = try draw_field(ctx, src, buffer, input, .{ .grow = grow });
    try draw_counter(ctx, &col, buffer.text(), counter, input.disabled);
    return result;
}

fn draw_counter(
    ctx: *Context,
    parent: *elements.Tree,
    bytes: []const u8,
    counter: CharacterCount,
    is_disabled: bool,
) Error!void {
    const count: u32 = @intCast(std.unicode.utf8CountCodepoints(bytes) catch bytes.len);
    var storage: [23]u8 = undefined;
    const text_label = switch (counter) {
        .total => std.mem.print(&storage, "{d}", .{count}) catch unreachable,
        .limit => |limit| std.mem.print(&storage, "{d} / {d}", .{ count, limit }) catch unreachable,
    };
    const over = counter == .limit and count > counter.limit;
    try parent.lower(ctx, elements.div()
        .id("counter")
        .w(.grow)
        .justify_end()
        .child(elements.label(text_label, .{
        .role = .small,
        .wrap = .none,
        .color = if (over and !is_disabled) .danger else .muted,
    })));
}

fn fitted_lines(
    ctx: *Context,
    bytes: []const u8,
    view: FieldOptions,
    grow: AutoGrow,
    caret: u32,
) u16 {
    var rows = Rows.projected(bytes, view, caret);
    var count: u16 = 0;
    for (0..grow.max_lines) |_| {
        _ = rows.next(ctx, bytes, view.role, view.wrap_width) orelse break;
        count += 1;
    }
    return @max(count, grow.min_lines);
}

fn input_hit(
    ctx: *Context,
    src: SourceLocation,
    options: FieldOptions,
) Error!element_file.Interaction {
    const id = try ctx.make_id(src, options.key);
    if (options.focus) |wanted| {
        if (wanted) {
            ctx.focus = id;
        } else if (ctx.focus == id) {
            ctx.focus = .none;
        }
    }
    return element_file.interact(ctx, src, id, .{
        .tab = .field,
        .tab_index = options.tab_index,
        .disabled = options.disabled,
        .click = false,
    });
}

/// Core chained-element field drawing and editing shared by `TextField` and `Editor`.
pub fn draw_field(
    ctx: *Context,
    src: SourceLocation,
    buffer: *TextBuffer,
    options: FieldOptions,
    frame: FieldFrame,
) Error!Result {
    assert(options.lines > 0);
    if (!options.multiline) assert(options.lines == 1);
    if (options.wrap_width != null) assert(options.multiline);
    if (options.code) |code| {
        assert(options.multiline);
        assert(options.wrap_width == null);
        assert(options.chips == null);
        assert(code.spans.len <= CodeLook.SPANS_MAX);
        assert(code.folds.len <= CodeLook.FOLDS_MAX);
        assert(code.decorations.len <= CodeLook.DECORATIONS_MAX);
    }
    if (options.presentation != .plain) {
        assert(!options.multiline);
        assert(options.chips == null);
    }
    const hit = frame.hit orelse try input_hit(ctx, src, options);
    const id = hit.id;
    const masked = options.presentation != .plain and !frame.revealed;
    const edit = try ctx.state(Edit, id, 0, .{ .caret = buffer.len, .anchor = buffer.len });
    const caret_before = edit.caret;
    const caret_to_set = buffer.caret_to != null;
    if (buffer.caret_to) |at| {
        if (buffer.anchor_to) |anchor_at| {
            edit.move(@min(anchor_at, buffer.len), false);
            edit.move(@min(at, buffer.len), true);
        } else {
            edit.move(@min(at, buffer.len), false);
        }
        buffer.caret_to = null;
        buffer.anchor_to = null;
        if (options.undo) |steps| {
            if (!buffer.undo_kept) steps.clear();
        }
        buffer.undo_kept = false;
    }
    edit.caret = @min(edit.caret, buffer.len);
    edit.anchor = @min(edit.anchor, buffer.len);
    var result: Result = .{};
    const label_type: metrics.LabelType = .{ .role = options.role, .style = options.type_style };
    const label_height = ctx.label_size(label_type, " ").height;
    const line_height = @max(options.min_line_height, label_height);
    const padding_y = if (options.embedded) options.embedded_padding else .text_pad;
    // A single-line field keeps its side inset in logical points. Its line height does not move.
    const padding_x = if (options.embedded or options.multiline) padding_y else .field_side_pad;
    const border: metrics.BorderKind = if (options.embedded) .none else .hairline;
    const inset_x: f32 = @floatFromInt(element_file.box_padding(&ctx.metrics, padding_x, border));
    const inset_y: f32 = @floatFromInt(element_file.box_padding(&ctx.metrics, padding_y, border));
    const caret_width: f32 = @floatFromInt(ctx.metrics.border(.thin));
    var gutter = gutter_width(ctx, options, buffer);
    var synced_version: ?u64 = null;
    const vbar_src = @src();
    const vbar_id = id_file.make(id, vbar_src, .none);
    var bar_dragged = false;
    if (hit.target) |target| {
        if (options.multiline and edit.previous_lines > 0 and
            edit.previous_total_lines > edit.previous_lines)
        {
            var prev_vbar: scroll.VerticalBar = .{
                .offset = @floatFromInt(edit.top_line),
                .view_height = @floatFromInt(edit.previous_lines),
                .content_height = @floatFromInt(edit.previous_total_lines),
            };
            if (scroll.VerticalBar.drag(&edit.vbar_grab, ctx, vbar_id, target.box, &prev_vbar)) {
                edit.top_line = @intFromFloat(@round(prev_vbar.offset));
                bar_dragged = true;
            }
        }
        const origin: Point = .{
            .x = target.box.x + inset_x + gutter,
            .y = target.box.y + inset_y,
        };
        var previous = options;
        previous.wrap_width = edit.previous_wrap_width;
        previous.presentation = if (edit.previous_masked) .password else .plain;
        sync_visual_chips(previous.chip_hook, buffer.text(), buffer.version, &synced_version);
        pointer(ctx, src, target, buffer.text(), edit, origin, line_height, previous);
    }
    edit.previous_wrap_width = options.wrap_width;
    if (edit.previous_masked != masked) edit.scroll_x = 0;
    edit.previous_masked = masked;
    if (frame.clear) {
        if (clear_text(ctx, buffer, edit, options)) {
            result.changed = true;
            result.prefix_since = @intCast(ctx.frame_events().len);
        }
    } else if (hit.focused or (!options.disabled and options.drop_hook != null)) {
        result = keys(ctx, src, buffer, edit, options, hit.focused, &synced_version);
        if (result.changed) gutter = gutter_width(ctx, options, buffer);
    }
    result.id = id;
    result.anchor = edit.anchor;
    result.focused = hit.focused;
    result.caret = edit.caret;
    // A composition shows spliced in at the caret, and the text wraps again with it.
    // Its bytes stay in the buffer's free room for this drawing only: they leave before return.
    const composition_all, const composition_cursor = ctx.composition();
    const max_pending_cp = remaining_codepoints(
        buffer,
        edit.caret,
        edit.caret,
        options.max_length,
    );
    const pending = if (hit.focused and !options.read_only)
        composition_fit(composition_all, buffer.bytes.len - buffer.len, max_pending_cp)
    else
        "";
    const pending_start = edit.caret;
    const pending_tail = buffer.len - pending_start;
    if (pending.len > 0) {
        @memmove(
            buffer.bytes[pending_start + pending.len ..][0..pending_tail],
            buffer.bytes[pending_start..][0..pending_tail],
        );
        @memcpy(buffer.bytes[pending_start..][0..pending.len], pending);
        buffer.version +%= 1;
    }
    defer if (pending.len > 0) {
        @memmove(
            buffer.bytes[pending_start..][0..pending_tail],
            buffer.bytes[pending_start + pending.len ..][0..pending_tail],
        );
        buffer.version +%= 1;
    };
    const shown = buffer.bytes[0 .. buffer.len + pending.len];
    const caret_kept = edit.caret;
    const anchor_kept = edit.anchor;
    if (pending.len > 0) {
        edit.caret += @intCast(@min(composition_cursor, pending.len));
        edit.anchor = edit.caret;
    }
    defer {
        edit.caret = caret_kept;
        edit.anchor = anchor_kept;
    }
    var view = if (result.changed) unfolded(options) else options;
    if (!masked) view.presentation = .plain;
    sync_visual_chips(view.chip_hook, shown, buffer.version, &synced_version);
    if (frame.grow) |bounds| {
        view.lines = fitted_lines(ctx, shown, view, bounds, edit.caret);
    }
    const lines = view.lines;
    const visual = if (view.wrap_width != null or has_folds(view))
        locate(ctx, shown, edit.*, view)
    else
        null;
    const caret_line = if (visual) |v| v.index else line_index(shown, edit.caret);
    const total_lines: u32 = if (!options.multiline)
        1
    else if (visual) |v| total: {
        var remaining = v.remaining;
        var count = v.index + 1;
        while (remaining.next(ctx, shown, options.role, options.wrap_width) != null) {
            count += 1;
        }
        break :total count;
    } else line_index(shown, @intCast(shown.len)) + 1;
    const max_top: u32 = total_lines -| lines;
    var wheeled = false;
    if (options.multiline and max_top > 0) {
        if (hit.target) |target| {
            for (ctx.frame_events()) |*event| {
                if (event.handled) continue;
                const wheel = switch (event.data) {
                    .wheel => |w| w,
                    else => continue,
                };
                if (ctx.match(event, target, @src()) != .yes) continue;
                const down, _ = scroll.wheel_axes(wheel);
                if (down == 0 or !std.math.isFinite(down)) continue;
                if ((down < 0 and edit.top_line == 0) or
                    (down > 0 and edit.top_line >= max_top))
                {
                    edit.wheel_rem = 0;
                    continue;
                }
                const rows = scroll.wheel_rows(&edit.wheel_rem, down);
                ctx.handle(event, @src());
                wheeled = true;
                if (rows != 0) {
                    const next_top: u32 = if (rows < 0)
                        edit.top_line -| @as(u32, @intCast(-rows))
                    else
                        @min(max_top, edit.top_line +| @as(u32, @intCast(rows)));
                    if (next_top != edit.top_line) {
                        edit.top_line = next_top;
                        ctx.refresh(src);
                    }
                }
            }
        }
    } else {
        edit.wheel_rem = 0;
    }
    const follow = !wheeled and !bar_dragged and
        (caret_to_set or edit.caret != caret_before or result.changed or pending.len > 0);
    if (follow) {
        if (caret_line < edit.top_line) edit.top_line = caret_line;
        if (caret_line >= edit.top_line + lines) edit.top_line = caret_line + 1 - lines;
    }
    if (edit.top_line > max_top) edit.top_line = max_top;
    edit.previous_total_lines = total_lines;
    edit.previous_lines = lines;
    edit.first = 0;
    if (options.multiline or options.width == .fit) {
        edit.scroll_x = 0;
    } else if (hit.target) |target| {
        const text = shown;
        const start = line_start(text, edit.caret);
        const line = text[start..line_end(text, edit.caret)];
        const inner = target.box.width - inset_x * 2;
        const first, edit.scroll_x = follow_caret(ctx, options.role, line, .{
            .caret = edit.caret - start,
            .scroll_x = edit.scroll_x,
            .inner = inner,
            .caret_width = caret_width,
            .masked = masked,
        });
        edit.first = start + first;
    } else {
        edit.scroll_x = 0;
        if (buffer.len > 0 and !options.disabled) ctx.refresh(src);
    }

    // Focus ring shows on keyboard Tab only (`hit.ring`); mouse focus shows caret without ring.
    const resolved = element_file.resolve(ctx, .input, .xs, .{
        .hover = hit.hovered,
        .focus = hit.ring,
        .disabled = options.disabled,
        .invalid = options.invalid,
    });
    const fixed_height = line_height * @as(f32, @floatFromInt(lines)) + inset_y * 2;
    const parent_id = ctx.scope.getLastOrNull() orelse .none;
    const accessible_label_text = resolved_accessible_name(ctx, options, masked);
    var tree = elements.open(ctx);
    defer tree.close();
    var box_el = elements.div()
        .flex_col()
        .with_id(id)
        .hit(hit)
        .invalid(options.invalid)
        .disabled(options.disabled)
        .tag(options.tag)
        .semantic(.text_field)
        .accessible_label(accessible_label_text)
        .px(padding_x)
        .py(padding_y)
        .w(options.width)
        .h(options.height orelse .{ .fixed = fixed_height })
        .overflow_hidden();
    const single_line = !options.multiline and lines == 1;
    if (single_line) box_el = box_el.justify_center();
    if (options.embedded) {
        box_el = box_el.bg(options.fill orelse .none);
    } else {
        box_el = box_el.style(.input);
        if (options.fill) |fill_token| box_el = box_el.bg(fill_token);
    }
    const data_before = ctx.data.items.len;
    var field_tree = try tree.begin(ctx, box_el);
    const value_span = if (!masked and buffer.len > 0)
        try ctx.add_text(buffer.bytes[0..buffer.len])
    else
        @import("ymui").event.Span.empty;
    for (ctx.data.items[data_before..]) |*item| {
        if (item.id != id) continue;
        item.parent = parent_id;
        item.value = value_span;
        item.semantic_state = .{
            .disabled = options.disabled,
            .focused = hit.focused,
            .invalid = options.invalid,
        };
    }
    const caret_visible = caret_line >= edit.top_line and caret_line < edit.top_line + lines;
    const row_offset: f32 = if (caret_visible) @floatFromInt(caret_line - edit.top_line) else 0;
    const leading = (line_height - label_height) / 2;
    const ink_anchor: command.InkAnchor = if (ctx.options.form_ink_alignment and
        single_line and options.code == null) .{ .input = id } else .none;
    var caret_owner = id;
    var caret_inset: Point = .{ .x = inset_x, .y = inset_y + row_offset * line_height + leading };
    if (options.multiline and max_top > 0) {
        ctx.record_scroll(.{
            .id = id,
            .wheel_id = id,
            .can_up = edit.top_line > 0,
            .can_down = edit.top_line < max_top,
        });
    }
    if (buffer.len == 0 and options.placeholder.len > 0 and
        (!hit.focused or (options.placeholder_focused and ctx.composition()[0].len == 0)))
    {
        const label_id = try field_tree.lower_id(ctx, elements.label(options.placeholder, .{
            .role = options.role,
            .type_style = options.type_style,
            .ink_anchor = ink_anchor,
            .color = .faint_text,
            .wrap = .none,
        }));
        if (single_line) {
            caret_owner = label_id;
            caret_inset = .{ .x = 0, .y = 0 };
        }
    } else {
        const caret_row = try draw_lines(ctx, &field_tree, src, shown, edit.*, .{
            .focused = hit.focused,
            .color = resolved.text(),
            .composition_start = pending_start,
            .composition_end = pending_start + @as(u32, @intCast(pending.len)),
            .caret_line = caret_line,
            .changed = result.changed,
            .gutter = gutter,
            .ink_anchor = ink_anchor,
        }, view, line_height);
        if (single_line and caret_row != .none) {
            caret_owner = caret_row;
            caret_inset = .{ .x = 0, .y = leading };
        }
    }
    if (options.multiline and ctx.metrics.unit == .pixel and max_top > 0) {
        if (hit.target) |target| {
            const draw_vbar_id = try ctx.make_id(vbar_src, .none);
            try scroll.VerticalBar.draw(ctx, draw_vbar_id, "editor_vbar", target.box, .{
                .offset = @floatFromInt(edit.top_line),
                .view_height = @floatFromInt(lines),
                .content_height = @floatFromInt(total_lines),
            });
        } else ctx.refresh(src);
    }
    field_tree.end(ctx);

    if (hit.focused and caret_visible) {
        const start = if (visual) |v| v.piece.start else line_start(shown, edit.caret);
        const prefix = span_width(
            ctx,
            options.role,
            shown,
            start,
            edit.caret,
            masked,
            view.chips,
            view.chip_hook,
            edit.caret,
        );
        const scroll_x = if (caret_owner != id and ctx.metrics.unit == .pixel) 0 else edit.scroll_x;
        ctx.set_caret(caret_owner, .{ .role = options.role, .box = .{
            .x = caret_inset.x + gutter + prefix - scroll_x,
            .y = caret_inset.y,
            .width = caret_width,
            .height = label_height,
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
    masked: bool,
};

/// The view of one line after the caret moved: the first drawn byte and the scroll offset.
/// The caret stays inside `inner`; extra room shows more of the start. A line that fits has
/// no offset. In pixels, draw the whole line to keep its glyph positions when it scrolls.
fn follow_caret(
    ctx: *Context,
    text_role: metrics.TextRole,
    line: []const u8,
    follow: Follow,
) struct { u32, f32 } {
    assert(follow.caret <= line.len);
    const total = display_width(ctx, text_role, line, follow.masked);
    if (total + follow.caret_width <= follow.inner) return .{ 0, 0 };
    const caret_x = display_width(ctx, text_role, line[0..follow.caret], follow.masked);
    const lowest = @max(0, caret_x + follow.caret_width - follow.inner);
    const highest = @max(lowest, @min(caret_x, total + follow.caret_width - follow.inner));
    const wanted = std.math.clamp(follow.scroll_x, lowest, highest);
    if (ctx.metrics.unit == .pixel) return .{ 0, wanted };
    // The first codepoint edge at or after `wanted`, not past the caret: a grapheme is never cut
    // at the left edge. Each step passes at least one byte.
    if (follow.masked) return mask_edge(ctx, text_role, line[0..follow.caret], wanted, .up);
    var at: u32 = 0;
    var w: f32 = 0;
    while (at < follow.caret and w < wanted) {
        at = next_boundary(line, at);
        w = ctx.text_size(text_role, line[0..at]).width;
    }
    return .{ at, w };
}

// A dot per code point keeps the value hidden without changing the edit buffer.
const MASK_GLYPH = "•";
const MASK_POINTS_PER_LABEL = 128;
const MASK_LABEL = label: {
    var bytes: [MASK_POINTS_PER_LABEL * MASK_GLYPH.len]u8 = undefined;
    for (0..MASK_POINTS_PER_LABEL) |index| {
        @memcpy(bytes[index * MASK_GLYPH.len ..][0..MASK_GLYPH.len], MASK_GLYPH);
    }
    break :label bytes;
};

/// The start of the composition that fits in `room` bytes and `max_cp` code points.
fn composition_fit(composition: []const u8, room: usize, max_cp: ?u32) []const u8 {
    var len = @min(composition.len, room);
    // A codepoint has at most 3 continuation bytes to step back over.
    for (0..3) |_| {
        if (len == 0 or len == composition.len) break;
        if (composition[len] & 0xc0 != 0x80) break;
        len -= 1;
    }
    const fitted = composition[0..len];
    if (max_cp) |limit| return truncate_codepoints(fitted, limit);
    return fitted;
}

fn display_width(
    ctx: *const Context,
    text_role: metrics.TextRole,
    bytes: []const u8,
    masked: bool,
) f32 {
    if (!masked) return ctx.text_size(text_role, bytes).width;
    return ctx.text_advance(text_role, MASK_GLYPH) * @as(f32, @floatFromInt(codepoints(bytes)));
}

/// Earliest chip starting at or after `from` from atomic `chips` and visual `hook.find`.
fn next_visual_chip(
    chips: ?text_edit.Chips,
    hook: ?ChipHook,
    text: []const u8,
    from: u32,
    caret: u32,
) ?text_edit.Range {
    const atomic = if (chips) |c| c.next(text, from) else null;
    const visual = if (hook) |h|
        if (h.find) |find_fn| find_fn(h.context, text, from, caret) else null
    else
        null;
    return earliest_chip(atomic, visual);
}

/// Visual width of `text[start..end]`, substituting `hook.width` for complete rendered chips.
fn span_width(
    ctx: *const Context,
    text_role: metrics.TextRole,
    text: []const u8,
    start: u32,
    end: u32,
    masked: bool,
    chips: ?text_edit.Chips,
    hook: ?ChipHook,
    caret: u32,
) f32 {
    if (start >= end) return 0;
    const h = hook orelse return display_width(ctx, text_role, text[start..end], masked);
    const width_fn = h.width orelse return display_width(ctx, text_role, text[start..end], masked);
    if (masked) return display_width(ctx, text_role, text[start..end], true);
    var chip = next_visual_chip(chips, hook, text, start, caret) orelse
        return ctx.text_size(text_role, text[start..end]).width;
    if (chip.start >= end) return ctx.text_size(text_role, text[start..end]).width;
    var total: f32 = 0;
    var at = start;
    for (0..(end - start) + 1) |_| {
        if (chip.start >= end) break;
        if (chip.start > at) total += ctx.text_size(text_role, text[at..chip.start]).width;
        if (chip.end <= end) {
            total += width_fn(h.context, ctx, text_role, text[chip.start..chip.end]);
            at = chip.end;
        } else {
            total += ctx.text_size(text_role, text[chip.start..end]).width;
            at = end;
            break;
        }
        chip = next_visual_chip(chips, hook, text, chip.end, caret) orelse break;
    }
    if (at < end) total += ctx.text_size(text_role, text[at..end]).width;
    return total;
}

const MaskRound = enum { up, nearest };

fn mask_edge(
    ctx: *Context,
    text_role: metrics.TextRole,
    bytes: []const u8,
    x: f32,
    rounding: MaskRound,
) struct { u32, f32 } {
    const unit = ctx.text_advance(text_role, MASK_GLYPH);
    if (unit <= 0) return .{ 0, 0 };
    const offset = @max(0, x) / unit;
    const rounded = if (rounding == .up) @ceil(offset) else @floor(offset + 0.5);
    const count = codepoints(bytes);
    const column: u32 = if (rounded >= @as(f32, @floatFromInt(count)))
        count
    else
        @intFromFloat(rounded);
    return .{ at_column(bytes, 0, column), unit * @as(f32, @floatFromInt(column)) };
}

fn draw_mask(
    ctx: *Context,
    parent: *elements.Tree,
    count: u32,
    part: usize,
    look_base: element_file.LabelOptions,
) Error!void {
    assert(part < 3);
    for (0..@divCeil(count, MASK_POINTS_PER_LABEL)) |chunk| {
        const points = @min(count - chunk * MASK_POINTS_PER_LABEL, MASK_POINTS_PER_LABEL);
        var look = look_base;
        look.key = .{ .number = (@as(u64, part) << 32) | chunk };
        try parent.lower(ctx, elements.label(MASK_LABEL[0 .. points * MASK_GLYPH.len], look));
    }
}

const LinesLook = struct {
    focused: bool,
    color: command.ColorToken,
    composition_start: u32,
    composition_end: u32,
    caret_line: u32,
    changed: bool,
    gutter: f32,
    ink_anchor: command.InkAnchor,
};

const NUMBER_BYTES_MAX = 12;

fn gutter_width(ctx: *const Context, options: FieldOptions, buffer: *const TextBuffer) f32 {
    const code = options.code orelse return 0;
    if (!code.line_numbers) return 0;
    const total = line_index(buffer.text(), buffer.len) + 1;
    var bytes: [NUMBER_BYTES_MAX]u8 = undefined;
    return ctx.text_size(options.role, line_number(&bytes, total - 1)).width;
}

fn line_number(bytes: *[NUMBER_BYTES_MAX]u8, line: u32) []const u8 {
    return std.mem.print(bytes, " {d} ", .{line + 1}) catch unreachable;
}

fn draw_lines(
    ctx: *Context,
    field_tree: *elements.Tree,
    src: SourceLocation,
    text: []const u8,
    edit: Edit,
    look: LinesLook,
    options: FieldOptions,
    line_height: f32,
) Error!Id {
    const shifted = ctx.metrics.unit == .pixel and !options.multiline and edit.scroll_x > 0;
    var lines_tree = if (shifted)
        try field_tree.begin(ctx, elements.div()
            .id("viewport")
            .w(.grow)
            .overflow_x_hidden()
            .child_offset(-edit.scroll_x, 0))
    else
        field_tree.*;
    defer if (shifted) lines_tree.end(ctx);
    const selection_start, const selection_end = edit.selection();
    assert(look.composition_start <= look.composition_end);
    const composing = look.focused and look.composition_end > look.composition_start;
    const show_selection = look.focused and edit.selected() and !composing;
    const color = look.color;
    var rows = Rows.projected(text, options, edit.caret);
    var line: u32 = 0;
    var source_line: u32 = 0;
    var caret_row: Id = .none;
    while (rows.next(ctx, text, options.role, options.wrap_width)) |piece| : (line += 1) {
        const start = piece.start;
        const end = piece.end;
        if (line >= edit.top_line + options.lines) break;
        if (line >= edit.top_line) {
            var row_el = elements.div()
                .key(line)
                .w(if (options.code != null) .grow else .fit)
                .h(.{ .fixed = line_height });
            if (options.min_line_height > 0) row_el = row_el.items_center();
            if (options.code) |code| {
                if (code.current_line and line == look.caret_line) {
                    row_el = row_el.bg(.line_active_bg);
                }
            }
            var row_tree = try lines_tree.begin(ctx, row_el);
            if (look.focused and line == look.caret_line) caret_row = row_tree.id;
            if (look.gutter > 0) {
                const active = if (options.code) |code|
                    code.current_line and line == look.caret_line
                else
                    false;
                try draw_line_number(
                    ctx,
                    &row_tree,
                    source_line,
                    look.gutter,
                    options.role,
                    active,
                );
            }
            const from = if (edit.first > start and edit.first <= end) edit.first else start;
            const middle_start, const middle_end = if (composing)
                .{ look.composition_start, look.composition_end }
            else if (show_selection)
                .{ selection_start, selection_end }
            else
                .{ end, end };
            const a = std.math.clamp(middle_start, from, end);
            const b = std.math.clamp(middle_end, from, end);
            const caret_here = composing and b > a;
            const masked = options.presentation != .plain;
            const parts = [3][]const u8{ text[from..a], text[a..b], text[b..end] };
            const starts = [3]u32{ from, a, b };
            for (parts, 0..) |part, index| {
                if (part.len == 0) continue;
                if (!masked and index == 1 and caret_here) {
                    try row_tree.lower(ctx, elements.label(part, .{
                        .key = .{ .number = index },
                        .role = options.role,
                        .type_style = options.type_style,
                        .ink_anchor = look.ink_anchor,
                        .color = color,
                        .mods = .{ .underline = true },
                        .wrap = .none,
                    }));
                    continue;
                }
                const chosen = index == 1 and show_selection;
                var part_tree = if (chosen) blk: {
                    var sel = elements.div().id("selection").bg(.text_selection);
                    if (options.min_line_height > 0) sel = sel.items_center();
                    break :blk try row_tree.begin(ctx, sel);
                } else row_tree;
                defer if (chosen) part_tree.end(ctx);
                if (masked) {
                    try draw_mask(ctx, &part_tree, codepoints(part), index, .{
                        .role = options.role,
                        .type_style = options.type_style,
                        .ink_anchor = switch (look.ink_anchor) {
                            .input => |anchor_id| .{ .input_mask = anchor_id },
                            else => look.ink_anchor,
                        },
                        .color = color,
                        .mods = .{ .underline = index == 1 and caret_here },
                        .text_width = .advance,
                        .wrap = .none,
                    });
                } else if (options.code != null and !look.changed and !composing) {
                    try draw_code_part(ctx, &part_tree, part, starts[index], color, options);
                } else {
                    const chips = if (index == 1 and caret_here) null else options.chips;
                    const hook = if (index == 1 and caret_here) null else options.chip_hook;
                    try draw_part(
                        ctx,
                        &part_tree,
                        src,
                        text,
                        starts[index],
                        part,
                        index,
                        .{
                            .role = options.role,
                            .type_style = options.type_style,
                            .ink_anchor = look.ink_anchor,
                            .color = color,
                            .wrap = .none,
                        },
                        chips,
                        hook,
                        edit.caret,
                    );
                }
            }
            if (rows.folded_after) {
                try row_tree.lower(ctx, elements.label("  [folded]", .{
                    .role = options.role,
                    .color = .muted,
                    .wrap = .none,
                }));
            }
            row_tree.end(ctx);
        }
        if (options.code != null and !rows.finished) {
            source_line += 1;
            if (rows.folded_after) {
                source_line += line_index(text[end + 1 ..], rows.start - end - 1);
            }
        }
    }
    return caret_row;
}

fn draw_line_number(
    ctx: *Context,
    row_tree: *elements.Tree,
    line: u32,
    w: f32,
    text_role: metrics.TextRole,
    active: bool,
) Error!void {
    var bytes: [NUMBER_BYTES_MAX]u8 = undefined;
    try row_tree.lower(ctx, elements.div()
        .id("gutter")
        .w(.{ .fixed = w })
        .justify_end()
        .child(elements.label(line_number(&bytes, line), .{
        .role = text_role,
        .color = if (active) .line_number_active else .line_number,
        .wrap = .none,
    })));
}

fn draw_code_part(
    ctx: *Context,
    part_tree: *elements.Tree,
    part: []const u8,
    start: u32,
    color: command.ColorToken,
    options: FieldOptions,
) Error!void {
    const code = options.code.?;
    const end = start + @as(u32, @intCast(part.len));
    var at = start;
    var index: usize = 0;
    var decoration_index: usize = 0;
    const edges_max = 2 * (CodeLook.SPANS_MAX + CodeLook.DECORATIONS_MAX) + 3;
    for (0..edges_max) |_| {
        if (at == end) return;
        while (index < code.spans.len and code.spans[index].end <= at) : (index += 1) {}
        var next = end;
        var span_role: command.CodeRole = .none;
        if (index < code.spans.len and !options.disabled) {
            const span = code.spans[index];
            if (at < span.start) {
                next = @min(next, span.start);
            } else {
                next = @min(next, span.end);
                span_role = span.role;
            }
        }
        var tint = color;
        var decorated = false;
        while (decoration_index < code.decorations.len) : (decoration_index += 1) {
            if (code.decorations[decoration_index].range.end > at) break;
        }
        if (decoration_index < code.decorations.len and !options.disabled) {
            const decoration = code.decorations[decoration_index];
            if (at < decoration.range.start) {
                next = @min(next, decoration.range.start);
            } else {
                next = @min(next, decoration.range.end);
                tint = decoration.color;
                decorated = true;
            }
        }
        var marked = false;
        if (code.match) |match| {
            if (at < match.start) {
                next = @min(next, match.start);
            } else if (at < match.end) {
                next = @min(next, match.end);
                marked = true;
            }
        }
        assert(next > at);
        try part_tree.lower(ctx, elements.label(part[at - start .. next - start], .{
            .key = .{ .number = at },
            .role = options.role,
            .type_style = options.type_style,
            .color = if (marked) .accent_text else tint,
            .code = if (marked or decorated) .none else span_role,
            .mods = .{ .underline = marked or decorated },
            .text_width = .advance,
            .wrap = .none,
        }));
        at = next;
    }
    assert(at == end);
}

fn draw_part(
    ctx: *Context,
    part_tree: *elements.Tree,
    src: SourceLocation,
    text: []const u8,
    start: u32,
    part: []const u8,
    index: usize,
    look_base: element_file.LabelOptions,
    chips_or_null: ?text_edit.Chips,
    hook: ?ChipHook,
    caret: u32,
) Error!void {
    const end: u32 = start + @as(u32, @intCast(part.len));
    if (chips_or_null == null and (hook == null or hook.?.find == null)) {
        return plain_part(ctx, part_tree, part, index, look_base);
    }
    var chip = next_visual_chip(chips_or_null, hook, text, start, caret) orelse
        return plain_part(ctx, part_tree, part, index, look_base);
    if (chip.start >= end) return plain_part(ctx, part_tree, part, index, look_base);
    var at = start;
    for (0..part.len + 1) |_| {
        const chip_start = @max(chip.start, at);
        const chip_end = @min(chip.end, end);
        if (chip_start > at) {
            try plain_part(ctx, part_tree, text[at..chip_start], at, look_base);
        }
        const token = text[chip_start..chip_end];
        const chip_id = try ctx.make_id(src, .{ .number = chip_start });
        const drawn = if (hook) |take| drawn: {
            if (chip_start != chip.start or chip_end != chip.end) break :drawn false;
            const kind: metrics.LabelType = .{
                .role = look_base.role,
                .style = look_base.type_style,
            };
            break :drawn try take.draw(take.context, ctx, token, chip_id, chip_start, kind);
        } else false;
        if (!drawn) {
            var accent_label = look_base;
            accent_label.color = .accent_text;
            try part_tree.lower(ctx, elements.div()
                .with_id(chip_id)
                .tag("chip")
                .bg(.raised)
                .child(elements.label(token, accent_label)));
        }
        at = chip_end;
        chip = next_visual_chip(chips_or_null, hook, text, chip.end, caret) orelse break;
        if (chip.start >= end) break;
    }
    if (at < end) try plain_part(ctx, part_tree, text[at..end], at, look_base);
}

fn plain_part(
    ctx: *Context,
    part_tree: *elements.Tree,
    part: []const u8,
    key_index: usize,
    look_base: element_file.LabelOptions,
) Error!void {
    var look = look_base;
    look.key = .{ .number = key_index };
    try part_tree.lower(ctx, elements.label(part, look));
}

/// The byte under `position`: its line from the top line, then the nearest codepoint edge.
fn byte_at(
    ctx: *Context,
    text: []const u8,
    edit: *Edit,
    origin: Point,
    line_height: f32,
    options: FieldOptions,
    view_caret: u32,
    position: Point,
    extend: bool,
) void {
    const rows = @max(0, @floor((position.y - origin.y) / line_height));
    const limit: f32 = @floatFromInt(text.len);
    const wanted = edit.top_line +| @as(u32, @intFromFloat(@min(rows, limit)));
    const piece = row_at(ctx, text, options, view_caret, wanted);
    const at = nearest(
        ctx,
        text,
        options,
        piece,
        position.x - origin.x + edit.scroll_x,
        view_caret,
    );
    edit.move(at, extend);
    edit.trailing = options.wrap_width != null and at == piece.end;
}

fn nearest(
    ctx: *Context,
    text: []const u8,
    options: FieldOptions,
    piece: text_wrap.Piece,
    x: f32,
    caret: u32,
) u32 {
    const text_role = options.role;
    const start = piece.start;
    const end = piece.end;
    if (options.presentation != .plain) {
        const at, _ = mask_edge(ctx, text_role, text[start..end], x, .nearest);
        return start + at;
    }
    const custom_w = options.chip_hook != null and options.chip_hook.?.width != null;
    var cursor: ChipCursor = .{};
    const first_atomic = if (custom_w) cursor.peek_atomic(options.chips, text, start) else null;
    const first_visual = if (custom_w)
        cursor.peek_visual(options.chip_hook, text, start, caret)
    else
        null;
    const first_chip = earliest_chip(first_atomic, first_visual);
    const line_has_chip = first_chip != null and first_chip.?.start < end;
    const span_chips = if (first_atomic != null and first_atomic.?.start < end)
        options.chips
    else
        null;
    var at = start;
    while (at < end) {
        var next = if (options.wrap_width != null)
            grapheme_after(ctx, text_role, text, at, end)
        else
            next_boundary(text, at);
        if (line_has_chip) {
            if (cursor.peek(span_chips, options.chip_hook, text, at, caret)) |chip| {
                if (chip.start == at and chip.end <= end) next = chip.end;
            }
        }
        const left = if (line_has_chip and at > first_chip.?.start)
            span_width(ctx, text_role, text, start, at, false, span_chips, options.chip_hook, caret)
        else
            ctx.text_size(text_role, text[start..at]).width;
        const right = if (line_has_chip and next > first_chip.?.start)
            span_width(
                ctx,
                text_role,
                text,
                start,
                next,
                false,
                span_chips,
                options.chip_hook,
                caret,
            )
        else
            ctx.text_size(text_role, text[start..next]).width;
        if (x < (left + right) / 2) break;
        at = next;
    }
    return at;
}

/// A left press places the caret (Shift keeps the anchor) and takes the capture; double-click
/// selects a word; triple-click selects a line; a drag with the capture moves the caret.
fn pointer(
    ctx: *Context,
    src: SourceLocation,
    target: context.Target,
    text: []const u8,
    edit: *Edit,
    origin: Point,
    line_height: f32,
    options: FieldOptions,
) void {
    const view_caret = edit.caret;
    for (ctx.frame_events()) |*event| {
        switch (event.data) {
            .mouse => |mouse| {
                if (mouse.button != .left) continue;
                if (ctx.match(event, target, @src()) != .yes) continue;
                ctx.handle(event, src);
                switch (mouse.action) {
                    .press => {
                        byte_at(
                            ctx,
                            text,
                            edit,
                            origin,
                            line_height,
                            options,
                            view_caret,
                            mouse.position,
                            mouse.mods.shift,
                        );
                        if (!mouse.mods.shift and mouse.clicks >= 2) {
                            select_clicks(text, edit, options, mouse.clicks);
                        }
                        ctx.capture_set(target.id);
                    },
                    .release => ctx.capture_release(target.id),
                }
            },
            .motion => |motion| {
                if (ctx.capture != target.id) continue;
                if (ctx.match(event, target, @src()) != .yes) continue;
                ctx.handle(event, src);
                byte_at(
                    ctx,
                    text,
                    edit,
                    origin,
                    line_height,
                    options,
                    view_caret,
                    motion.position,
                    true,
                );
            },
            else => {},
        }
    }
}

fn select_clicks(text: []const u8, edit: *Edit, options: FieldOptions, clicks: u8) void {
    const len: u32 = @intCast(text.len);
    if (len == 0) return;
    if (options.presentation != .plain) {
        edit.anchor = 0;
        edit.caret = len;
        edit.trailing = false;
        return;
    }
    if (clicks >= 3) {
        edit.anchor = if (options.multiline) line_start(text, edit.caret) else 0;
        edit.caret = if (options.multiline) line_end(text, edit.caret) else len;
        edit.trailing = false;
        return;
    }
    var range = text_edit.word_range(text, edit.caret);
    if (options.chips) |chips| {
        var from: u32 = 0;
        for (0..text.len + 1) |_| {
            const chip = chips.next(text, from) orelse break;
            if (chip.start >= range.end) break;
            if (chip.end > range.start) {
                range.start = @min(range.start, chip.start);
                range.end = @max(range.end, chip.end);
            }
            if (chip.end <= from) break;
            from = chip.end;
        }
    }
    edit.anchor = range.start;
    edit.caret = range.end;
    edit.trailing = false;
}

fn remaining_codepoints(
    buffer: *const TextBuffer,
    start: u32,
    end: u32,
    limit: ?u32,
) ?u32 {
    const cap = limit orelse return null;
    const kept = codepoints(buffer.bytes[0..start]) + codepoints(buffer.bytes[end..buffer.len]);
    return cap -| kept;
}

fn truncate_codepoints(bytes: []const u8, max_cp: u32) []const u8 {
    var at: u32 = 0;
    var count: u32 = 0;
    while (at < bytes.len and count < max_cp) {
        at = next_boundary(bytes, at);
        count += 1;
    }
    return bytes[0..at];
}

fn limit_insert(
    buffer: *const TextBuffer,
    start: u32,
    end: u32,
    text: []const u8,
    max_len: ?u32,
) []const u8 {
    const cap = remaining_codepoints(buffer, start, end, max_len) orelse return text;
    return truncate_codepoints(text, cap);
}

fn keys(
    ctx: *Context,
    src: SourceLocation,
    buffer: *TextBuffer,
    edit: *Edit,
    options: FieldOptions,
    focused: bool,
    synced_version: *?u64,
) Result {
    var result: Result = .{};
    var composing = ctx.composing_at_begin;
    const caret_before = edit.caret;
    const len_before = buffer.len;
    for (ctx.frame_events(), 0..) |*event, index| {
        if (event.handled) continue;
        if (!focused and event.data != .drop) continue;
        const first: ?u8 = if (buffer.len > 0) buffer.bytes[0] else null;
        const from, const to = edit.selection();
        const replaces_selection = buffer.len > 0 and from == 0 and to == buffer.len;
        const inserts_text = switch (event.data) {
            .paste => true,
            .key => |key| key.code == .codepoint and key.text.len > 0 and
                !key.mods.ctrl and !key.mods.super and !key.mods.alt,
            else => false,
        };
        defer {
            const next: ?u8 = if (buffer.len > 0) buffer.bytes[0] else null;
            if (first != next or (replaces_selection and inserts_text and event.handled and
                !options.read_only))
            {
                result.prefix_since = @intCast(index + 1);
            }
        }
        switch (event.data) {
            .compose => |compose| {
                composing = !options.read_only and compose.text.len > 0;
                ctx.handle(event, src);
            },
            .drop => |drop| {
                if (options.read_only) continue;
                const hook = options.drop_hook orelse continue;
                var start = edit.caret;
                var end = edit.caret;
                switch (drop.source) {
                    .pointer => {
                        const target = ctx.target_of(hook.target_id) orelse continue;
                        if (ctx.capture != .none) continue;
                        if (ctx.match(event, target, src) != .yes) continue;
                    },
                    .file_picker => {},
                    .clipboard_image, .clipboard_file => {
                        if (!focused) continue;
                        start, end = edit.selection();
                    },
                }
                const val = hook.format(
                    hook.context,
                    drop.source,
                    ctx.event_text(drop.path),
                    buffer.text(),
                    start,
                ) orelse continue;
                if (val.len > buffer.bytes.len - buffer.len + end - start) continue;
                if (remaining_codepoints(buffer, start, end, options.max_length)) |cap| {
                    if (codepoints(val) > cap) continue;
                }
                record(ctx, buffer, edit, options, .step, true);
                const added = buffer.replace(start, end, val);
                edit.move(start + added, false);
                result.changed = true;
                ctx.handle(event, src);
            },
            .paste => |paste| {
                if (options.read_only) {
                    ctx.handle(event, src);
                    continue;
                }
                const raw = ctx.event_text(paste.text);
                const hooked = if (options.paste_hook) |hook| hook.function(
                    hook.context,
                    raw,
                ) else null;
                const pasted = hooked orelse raw;
                const start, const end = edit.selection();
                const allowed = limit_insert(buffer, start, end, pasted, options.max_length);
                if (allowed.len > 0 or start != end) {
                    record(ctx, buffer, edit, options, .step, true);
                    if (options.multiline) {
                        _ = insert(buffer, edit, pasted, options.max_length);
                    } else {
                        _ = insert_one_line(buffer, edit, pasted, options.max_length);
                    }
                    result.changed = true;
                }
                ctx.handle(event, src);
            },
            .key => |key| {
                if (composing and !options.read_only) {
                    if (key.text.len == 0) {
                        ctx.handle(event, src);
                        continue;
                    }
                    composing = false;
                }
                const current = if (result.changed) unfolded(options) else options;
                sync_visual_chips(
                    current.chip_hook,
                    buffer.text(),
                    buffer.version,
                    synced_version,
                );
                if (key_edit(ctx, buffer, edit, key, current, &result)) ctx.handle(event, src);
            },
            else => {},
        }
    }
    if (options.chips) |chips| {
        if (edit.caret != caret_before or buffer.len != len_before) {
            const direction: Direction = if (buffer.len != len_before)
                .none
            else if (edit.caret > caret_before)
                .forward
            else
                .backward;
            const at = text_edit.snap_to_chip(chips, buffer.text(), edit.caret, direction);
            assert(at <= buffer.len);
            if (!edit.selected()) edit.anchor = at;
            edit.caret = at;
        }
    }
    return result;
}

fn record(
    ctx: *const Context,
    buffer: *const TextBuffer,
    edit: *const Edit,
    options: FieldOptions,
    kind: Undo.Kind,
    force: bool,
) void {
    const steps = options.undo orelse return;
    steps.record(buffer.snapshot(edit.caret, edit.anchor), kind, force, ctx.now_ms);
}

fn moved(options: FieldOptions) void {
    if (options.undo) |steps| steps.moved();
}

fn clear_text(ctx: *Context, buffer: *TextBuffer, edit: *Edit, options: FieldOptions) bool {
    if (options.disabled or options.read_only or buffer.len == 0) return false;
    record(ctx, buffer, edit, options, .step, true);
    _ = buffer.replace(0, buffer.len, "");
    edit.move(0, false);
    return true;
}

fn insert(buffer: *TextBuffer, edit: *Edit, text: []const u8, max_len: ?u32) bool {
    const start, const end = edit.selection();
    const limited = limit_insert(buffer, start, end, text, max_len);
    if (limited.len == 0 and start == end) return false;
    const added = buffer.replace(start, end, limited);
    edit.move(start + added, false);
    return true;
}

fn type_text(
    ctx: *const Context,
    buffer: *TextBuffer,
    edit: *Edit,
    options: FieldOptions,
    text: []const u8,
) bool {
    const start, const end = edit.selection();
    const limited = limit_insert(buffer, start, end, text, options.max_length);
    if (limited.len == 0 and start == end) return false;
    record(ctx, buffer, edit, options, .insert, edit.selected());
    const added = buffer.replace_from(start, end, limited, .typing);
    edit.move(start + added, false);
    return true;
}

fn delete_to(
    ctx: *Context,
    buffer: *TextBuffer,
    edit: *Edit,
    options: FieldOptions,
    to: u32,
) bool {
    assert(to <= buffer.len);
    var start, var end = edit.selection();
    const selected = start != end;
    if (!selected) {
        start = @min(edit.caret, to);
        end = @max(edit.caret, to);
    }
    if (start == end) return false;
    record(ctx, buffer, edit, options, .delete, selected);
    _ = buffer.replace(start, end, "");
    edit.move(start, false);
    return true;
}

/// A paste on one line: each new line becomes a space, in one edit, respecting `max_len`.
fn insert_one_line(buffer: *TextBuffer, edit: *Edit, text: []const u8, max_len: ?u32) bool {
    const start, const end = edit.selection();
    var cap = remaining_codepoints(buffer, start, end, max_len);
    if (cap != null and cap.? == 0 and start == end) return false;
    var at = start;
    var rest = text;
    var first = true;
    for (0..text.len + 1) |_| {
        const cut = std.mem.findScalar(u8, rest, '\n');
        var part = std.mem.trimEnd(u8, rest[0 .. cut orelse rest.len], "\r");
        if (cap) |left| {
            part = truncate_codepoints(part, left);
            cap = left -| codepoints(part);
        }
        const removed = if (first) end - start else 0;
        first = false;
        at += buffer.replace(at, at + removed, part);
        const next = cut orelse break;
        if (cap) |left| {
            if (left == 0) break;
            cap = left - 1;
        }
        at += buffer.replace(at, at, " ");
        rest = rest[next + 1 ..];
    }
    edit.move(at, false);
    return true;
}

/// How far a move or a delete goes.
const Unit = enum(u8) { grapheme, subword, word, line };

/// What an edit key does.
const Command = union(enum) {
    left: Unit,
    right: Unit,
    delete_back: Unit,
    delete_forward: Unit,
    /// To the end of the line; at its end, the new line.
    kill_line,
    line_start,
    line_end,
    text_start,
    text_end,
    select_all,
    copy,
    cut,
    undo,
    redo,
};

/// The one modifier held with a key, besides Shift.
const Held = enum(u8) { none, alt, ctrl, super };

const ShiftRule = enum(u8) { any, without, with };

const Binding = struct {
    code: event_file.KeyCode,
    /// The key's codepoint when `code` is `.codepoint`.
    codepoint: u21 = 0,
    held: Held,
    shift: ShiftRule = .any,
    command: Command,
};

/// Standard OS word/line bindings: Alt and Ctrl step whole words (or code words inside a word
/// scope), Super (macOS Command) steps to line edges.
const WORD_BINDINGS_DEFAULT = [_]Binding{
    .{ .code = .left, .held = .alt, .command = .{ .left = .word } },
    .{ .code = .left, .held = .ctrl, .command = .{ .left = .word } },
    .{ .code = .left, .held = .super, .command = .{ .left = .line } },
    .{ .code = .right, .held = .alt, .command = .{ .right = .word } },
    .{ .code = .right, .held = .ctrl, .command = .{ .right = .word } },
    .{ .code = .right, .held = .super, .command = .{ .right = .line } },
    .{ .code = .backspace, .held = .alt, .command = .{ .delete_back = .word } },
    .{ .code = .backspace, .held = .ctrl, .command = .{ .delete_back = .word } },
    .{ .code = .backspace, .held = .super, .command = .{ .delete_back = .line } },
    .{ .code = .delete, .held = .alt, .command = .{ .delete_forward = .word } },
    .{ .code = .delete, .held = .ctrl, .command = .{ .delete_forward = .word } },
    .{ .code = .delete, .held = .super, .command = .{ .delete_forward = .line } },
};

/// Granular sub-word bindings: Alt and Ctrl step sub-words across all text; Super (macOS Command)
/// steps to line edges.
const WORD_BINDINGS_GRANULAR = [_]Binding{
    .{ .code = .left, .held = .alt, .command = .{ .left = .subword } },
    .{ .code = .left, .held = .ctrl, .command = .{ .left = .subword } },
    .{ .code = .left, .held = .super, .command = .{ .left = .line } },
    .{ .code = .right, .held = .alt, .command = .{ .right = .subword } },
    .{ .code = .right, .held = .ctrl, .command = .{ .right = .subword } },
    .{ .code = .right, .held = .super, .command = .{ .right = .line } },
    .{ .code = .backspace, .held = .alt, .command = .{ .delete_back = .subword } },
    .{ .code = .backspace, .held = .ctrl, .command = .{ .delete_back = .subword } },
    .{ .code = .backspace, .held = .super, .command = .{ .delete_back = .line } },
    .{ .code = .delete, .held = .alt, .command = .{ .delete_forward = .subword } },
    .{ .code = .delete, .held = .ctrl, .command = .{ .delete_forward = .subword } },
    .{ .code = .delete, .held = .super, .command = .{ .delete_forward = .line } },
};

/// The shared edit keys across both word-edit modes. Shift with a move extends the selection.
/// Ctrl or Super with a letter is an edit shortcut (a terminal sends no Super).
const BINDINGS = [_]Binding{
    .{ .code = .left, .held = .none, .command = .{ .left = .grapheme } },
    .{ .code = .right, .held = .none, .command = .{ .right = .grapheme } },
    .{ .code = .backspace, .held = .none, .command = .{ .delete_back = .grapheme } },
    .{ .code = .delete, .held = .none, .command = .{ .delete_forward = .grapheme } },
    .{ .code = .home, .held = .none, .command = .line_start },
    .{ .code = .end, .held = .none, .command = .line_end },
    .{ .code = .up, .held = .super, .command = .text_start },
    .{ .code = .down, .held = .super, .command = .text_end },
    .{
        .code = .codepoint,
        .codepoint = 'k',
        .held = .ctrl,
        .shift = .without,
        .command = .kill_line,
    },
    .{ .code = .codepoint, .codepoint = 'a', .held = .ctrl, .command = .select_all },
    .{ .code = .codepoint, .codepoint = 'a', .held = .super, .command = .select_all },
    .{ .code = .codepoint, .codepoint = 'c', .held = .ctrl, .command = .copy },
    .{ .code = .codepoint, .codepoint = 'c', .held = .super, .command = .copy },
    .{ .code = .codepoint, .codepoint = 'x', .held = .ctrl, .command = .cut },
    .{ .code = .codepoint, .codepoint = 'x', .held = .super, .command = .cut },
    .{ .code = .codepoint, .codepoint = 'z', .held = .ctrl, .shift = .without, .command = .undo },
    .{ .code = .codepoint, .codepoint = 'z', .held = .super, .shift = .without, .command = .undo },
    .{ .code = .codepoint, .codepoint = 'z', .held = .ctrl, .shift = .with, .command = .redo },
    .{ .code = .codepoint, .codepoint = 'z', .held = .super, .shift = .with, .command = .redo },
};

fn held_of(mods: event_file.Modifiers) ?Held {
    const count = @as(
        u8,
        @intFromBool(mods.alt),
    ) + @intFromBool(mods.ctrl) + @intFromBool(mods.super);
    if (count > 1) return null;
    if (mods.alt) return .alt;
    if (mods.ctrl) return .ctrl;
    if (mods.super) return .super;
    return .none;
}

fn match_binding(bindings: []const Binding, key: event_file.Key, held: Held) ?Command {
    for (bindings) |binding| {
        if (binding.code != key.code or binding.held != held) continue;
        if (key.code == .codepoint and binding.codepoint != key.codepoint) continue;
        const shift_ok = switch (binding.shift) {
            .any => true,
            .without => !key.mods.shift,
            .with => key.mods.shift,
        };
        if (shift_ok) return binding.command;
    }
    return null;
}

/// The command of a key in the active word-edit table or BINDINGS, or null.
fn command_of(key: event_file.Key, mode: WordEditMode) ?Command {
    const held = held_of(key.mods) orelse return null;
    const word_bindings: []const Binding = switch (mode) {
        .default => &WORD_BINDINGS_DEFAULT,
        .granular => &WORD_BINDINGS_GRANULAR,
    };
    return match_binding(word_bindings, key, held) orelse match_binding(&BINDINGS, key, held);
}

/// One key; true when the input took it.
fn key_edit(
    ctx: *Context,
    buffer: *TextBuffer,
    edit: *Edit,
    key: event_file.Key,
    options: FieldOptions,
    result: *Result,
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
        if (options.read_only) return true;
        if (type_text(ctx, buffer, edit, options, "\n")) result.changed = true;
        return true;
    }
    if (command_of(key, options.word_edit_mode)) |key_command| {
        return run_command(ctx, buffer, edit, key_command, mods.shift, options, result);
    }
    if (mods.alt or mods.ctrl or mods.super) return false;
    const extend = mods.shift;
    switch (key.code) {
        .codepoint => {
            const typed = ctx.event_text(key.text);
            if (typed.len == 0) return false;
            if (options.read_only) return true;
            if (type_text(ctx, buffer, edit, options, typed)) result.changed = true;
        },
        .enter => {
            if (!multiline) {
                result.submitted = true;
                return true;
            }
            if (extend) return false;
            if (options.read_only) return true;
            if (type_text(ctx, buffer, edit, options, "\n")) result.changed = true;
        },
        .up, .down => {
            if (!multiline) return false;
            if (options.wrap_width != null or has_folds(options)) {
                const here = locate(ctx, text, edit.*, options);
                const up = key.code == .up;
                if ((up and here.index == 0) or (!up and here.remaining.finished)) {
                    if (options.history_keys and !extend and !edit.selected()) return false;
                    edit.move(if (up) 0 else buffer.len, extend);
                } else {
                    const index = if (up) here.index - 1 else here.index + 1;
                    const to = row_at(ctx, text, options, edit.caret, index);
                    const prefix = text[here.piece.start..edit.caret];
                    const at = if (options.wrap_width != null)
                        nearest(
                            ctx,
                            text,
                            options,
                            to,
                            span_width(
                                ctx,
                                options.role,
                                text,
                                here.piece.start,
                                edit.caret,
                                false,
                                options.chips,
                                options.chip_hook,
                                edit.caret,
                            ),
                            edit.caret,
                        )
                    else
                        at_column(text, to.start, codepoints(prefix));
                    edit.move(at, extend);
                    edit.trailing = options.wrap_width != null and at == to.end;
                }
                moved(options);
                return true;
            }
            const start = line_start(text, edit.caret);
            const column = codepoints(text[start..edit.caret]);
            if (options.history_keys and !extend and !edit.selected()) {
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
            moved(options);
        },
        .escape => {
            if (options.escape == .clear and clear_text(ctx, buffer, edit, options)) {
                result.changed = true;
                return true;
            }
            if (!edit.selected()) return false;
            edit.anchor = edit.caret;
        },
        else => return false,
    }
    return true;
}

/// The code word edge in the input's word scope, for a word or line step in `.default` mode;
/// null outside it or in `.granular` mode (where sub-word and line keys already apply globally).
fn scoped_target(
    options: FieldOptions,
    text: []const u8,
    caret: u32,
    unit: Unit,
    direction: Direction,
) ?u32 {
    if (options.word_edit_mode != .default or unit == .grapheme) return null;
    return text_edit.scoped_word_target(options.word_scope, text, caret, direction);
}

/// One edit command; true when the input took the key.
fn run_command(
    ctx: *Context,
    buffer: *TextBuffer,
    edit: *Edit,
    edit_command: Command,
    extend: bool,
    options: FieldOptions,
    result: *Result,
) bool {
    if (options.read_only) switch (edit_command) {
        .delete_back, .delete_forward, .kill_line, .cut, .undo, .redo => return true,
        else => {},
    };
    const text = buffer.text();
    const caret = edit.caret;
    switch (edit_command) {
        .left => |unit| {
            const scoped = scoped_target(options, text, caret, unit, .backward);
            const start, _ = edit.selection();
            const at = if (scoped != null and scoped.? != caret) scoped.? else switch (unit) {
                .subword => text_edit.code_word_target(text, caret, .backward),
                .word => text_edit.word_left(text, caret),
                .line => line_start(text, caret),
                .grapheme => if (edit.selected() and !extend) start else previous_boundary(
                    text,
                    caret,
                ),
            };
            edit.move(at, extend);
            moved(options);
        },
        .right => |unit| {
            const scoped = scoped_target(options, text, caret, unit, .forward);
            _, const end = edit.selection();
            const at = if (scoped != null and scoped.? != caret) scoped.? else switch (unit) {
                .subword => text_edit.code_word_target(text, caret, .forward),
                .word => text_edit.word_right(text, caret),
                .line => line_end(text, caret),
                .grapheme => if (edit.selected() and !extend) end else next_boundary(text, caret),
            };
            edit.move(at, extend);
            moved(options);
        },
        .delete_back => |unit| {
            var to = scoped_target(options, text, caret, unit, .backward) orelse switch (unit) {
                .subword => text_edit.code_word_target(text, caret, .backward),
                .word => text_edit.word_left(text, caret),
                .line => line_start(text, caret),
                .grapheme => previous_boundary(text, caret),
            };
            // At a line start, the new line before it.
            if (unit == .line and to == caret) to = previous_boundary(text, caret);
            if (options.chips) |chips| {
                if (!edit.selected()) to = text_edit.snap_to_chip(chips, text, to, .backward);
            }
            if (delete_to(ctx, buffer, edit, options, to)) result.changed = true;
        },
        .delete_forward => |unit| {
            var to = scoped_target(options, text, caret, unit, .forward) orelse switch (unit) {
                .subword => text_edit.code_word_target(text, caret, .forward),
                .word => text_edit.word_right(text, caret),
                .line => line_end(text, caret),
                .grapheme => next_boundary(text, caret),
            };
            // At a line end, the new line after it.
            if (unit == .line and to == caret) to = next_boundary(text, caret);
            if (options.chips) |chips| {
                if (!edit.selected()) to = text_edit.snap_to_chip(chips, text, to, .forward);
            }
            if (delete_to(ctx, buffer, edit, options, to)) result.changed = true;
        },
        .kill_line => {
            const end = line_end(text, caret);
            const to = if (end > caret) end else next_boundary(text, caret);
            if (delete_to(ctx, buffer, edit, options, to)) result.changed = true;
        },
        .line_start => {
            const at = if (options.wrap_width != null)
                locate(ctx, text, edit.*, options).piece.start
            else
                line_start(text, caret);
            edit.move(at, extend);
            moved(options);
        },
        .line_end => {
            const at = if (options.wrap_width != null)
                locate(ctx, text, edit.*, options).piece.end
            else
                line_end(text, caret);
            edit.move(at, extend);
            edit.trailing = options.wrap_width != null;
            moved(options);
        },
        .text_start, .text_end => {
            if (!options.multiline) return false;
            edit.move(if (edit_command == .text_start) 0 else buffer.len, extend);
            moved(options);
        },
        .select_all => {
            edit.anchor = 0;
            edit.caret = buffer.len;
            moved(options);
        },
        .copy, .cut => {
            if (options.presentation != .plain) return true;
            const start, const end = edit.selection();
            if (start == end) return false;
            ctx.copy(text[start..end]) catch return false;
            if (edit_command == .cut) {
                record(ctx, buffer, edit, options, .step, true);
                _ = insert(buffer, edit, "", options.max_length);
                result.changed = true;
            }
        },
        .undo, .redo => {
            const steps = options.undo orelse return false;
            const current = buffer.snapshot(edit.caret, edit.anchor);
            const step = (switch (edit_command) {
                .undo => steps.undo_step(current),
                .redo => steps.redo_step(current),
                else => unreachable,
            }) orelse return true;
            _ = buffer.replace(0, buffer.len, step.text);
            buffer.typed_prefix = @min(step.typed_prefix, buffer.len);
            edit.move(@min(step.caret, buffer.len), false);
            edit.anchor = @min(step.anchor, buffer.len);
            result.changed = true;
        },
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
