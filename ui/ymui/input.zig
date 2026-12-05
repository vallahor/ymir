//! The text input: `Input.new(key).value(&buffer).placeholder("Name").show(ctx, @src())`
//! draws it and returns its result (the change, the submit, the caret). `.element()` puts the
//! same input in an element tree; its `on_change` and `on_submit` listeners run.
//!
//! A multiline input with `auto_grow` or `counter` is a text area: it grows with its lines, and
//! a count of its code points shows below it.

const Input = @This();
const std = @import("std");
const command = @import("command.zig");
const context = @import("context.zig");
const element_file = @import("element.zig");
const elements = @import("elements.zig");
const id_file = @import("id.zig");
const metrics = @import("metrics.zig");
const text_edit = @import("text_edit.zig");
const text_input = @import("text_input.zig");
const tooltip_file = @import("kit/tooltip.zig");

const Context = context.Context;
const Error = context.Error;
const Id = id_file.Id;
const Key = id_file.Key;
const SourceLocation = std.lang.SourceLocation;
const TextBuffer = text_input.TextBuffer;

/// The text; `show` needs it. It lives for the frame that draws the input.
target: ?*TextBuffer = null,
look: text_input.InputOptions = .{},
grow: ?text_input.AutoGrow = null,
count: ?text_input.CharacterCount = null,

pub fn new(key: Key) Input {
    return .{ .look = .{ .key = key } };
}

pub fn value(input: Input, buffer: *TextBuffer) Input {
    var next = input;
    next.target = buffer;
    return next;
}

/// The name of the input for assistive technology.
pub fn label(input: Input, text: []const u8) Input {
    var next = input;
    next.look.accessible_label = text;
    return next;
}

pub fn tag(input: Input, name: []const u8) Input {
    var next = input;
    next.look.tag = name;
    return next;
}

/// A faint text in an empty input.
pub fn placeholder(input: Input, text: []const u8) Input {
    var next = input;
    next.look.placeholder = text;
    return next;
}

/// Keep the placeholder while the input holds the focus.
pub fn placeholder_focused(input: Input, flag: bool) Input {
    var next = input;
    next.look.placeholder_focused = flag;
    return next;
}

pub fn role(input: Input, text_role: metrics.TextRole) Input {
    var next = input;
    next.look.role = text_role;
    return next;
}

pub fn type_style(input: Input, style: metrics.TypeStyle) Input {
    var next = input;
    next.look.type_style = style;
    return next;
}

/// Many lines: Enter types a new line. One line: Enter submits, and a paste puts spaces for
/// its new lines.
pub fn multiline(input: Input, flag: bool) Input {
    var next = input;
    next.look.multiline = flag;
    return next;
}

/// Available text width after insets and the caret. Null keeps hard lines.
pub fn wrap_width(input: Input, available: ?f32) Input {
    var next = input;
    next.look.wrap_width = available;
    return next;
}

pub fn enter(input: Input, enter_key: text_input.EnterKey) Input {
    var next = input;
    next.look.enter = enter_key;
    return next;
}

pub fn escape(input: Input, escape_key: text_input.EscapeKey) Input {
    var next = input;
    next.look.escape = escape_key;
    return next;
}

/// Many lines: Up on the first line and Down on the last line stay for the caller.
pub fn history_keys(input: Input, flag: bool) Input {
    var next = input;
    next.look.history_keys = flag;
    return next;
}

/// Null: the focus follows Tab and the pointer. True takes the focus, false gives it up.
pub fn focus(input: Input, wanted: ?bool) Input {
    var next = input;
    next.look.focus = wanted;
    return next;
}

/// The lines in view (many lines); the view follows the caret.
pub fn lines(input: Input, count: u16) Input {
    var next = input;
    next.look.lines = count;
    return next;
}

/// Reserve leading for inline elements taller than the label.
pub fn min_line_height(input: Input, line_height: f32) Input {
    var next = input;
    next.look.min_line_height = line_height;
    return next;
}

pub fn width(input: Input, sizing: element_file.Sizing) Input {
    var next = input;
    next.look.width = sizing;
    return next;
}

/// Null sizes the field from its visible lines.
pub fn height(input: Input, sizing: ?element_file.Sizing) Input {
    var next = input;
    next.look.height = sizing;
    return next;
}

/// The parent draws the border.
pub fn embedded(input: Input, flag: bool) Input {
    var next = input;
    next.look.embedded = flag;
    return next;
}

pub fn embedded_padding(input: Input, space: metrics.Space) Input {
    var next = input;
    next.look.embedded_padding = space;
    return next;
}

pub fn fill(input: Input, color: ?command.ColorToken) Input {
    var next = input;
    next.look.fill = color;
    return next;
}

pub fn disabled(input: Input, flag: bool) Input {
    var next = input;
    next.look.disabled = flag;
    return next;
}

/// Allow focus, movement, selection and copy, but not user edits.
pub fn read_only(input: Input, flag: bool) Input {
    var next = input;
    next.look.read_only = flag;
    return next;
}

/// Password presentation applies to a single line without chips.
pub fn presentation(input: Input, shown: text_input.Presentation) Input {
    var next = input;
    next.look.presentation = shown;
    return next;
}

/// Show Clear next to a nonempty, editable single line.
pub fn clear_button(input: Input, flag: bool) Input {
    var next = input;
    next.look.clear_button = flag;
    return next;
}

/// The value is not valid: the field shows the invalid look.
pub fn invalid(input: Input, flag: bool) Input {
    var next = input;
    next.look.invalid = flag;
    return next;
}

pub fn tab_index(input: Input, index: u16) Input {
    var next = input;
    next.look.tab_index = index;
    return next;
}

/// The undo steps of the text. A text set from outside (`TextBuffer.caret_to`) clears them.
pub fn undo(input: Input, steps: ?*text_input.Undo) Input {
    var next = input;
    next.look.undo = steps;
    return next;
}

/// Where the word keys step code words (an @mention).
pub fn word_scope(input: Input, scope: ?text_edit.WordScope) Input {
    var next = input;
    next.look.word_scope = scope;
    return next;
}

/// The atomic tokens: each shows as a chip and a delete takes one whole.
pub fn chips(input: Input, tokens: ?text_edit.Chips) Input {
    var next = input;
    next.look.chips = tokens;
    return next;
}

pub fn chip_hook(input: Input, hook: ?text_input.ChipHook) Input {
    var next = input;
    next.look.chip_hook = hook;
    return next;
}

pub fn paste_hook(input: Input, hook: ?text_input.PasteHook) Input {
    var next = input;
    next.look.paste_hook = hook;
    return next;
}

pub fn drop_hook(input: Input, hook: ?text_input.DropHook) Input {
    var next = input;
    next.look.drop_hook = hook;
    return next;
}

/// A multiline code field with no soft wrap or chips.
pub fn code(input: Input, look_of_code: ?text_input.CodeLook) Input {
    var next = input;
    next.look.code = look_of_code;
    return next;
}

/// A text area that grows from `min_lines` to `max_lines`. Leave `height` null; `wrap_width`
/// wraps its lines.
pub fn auto_grow(input: Input, grow: text_input.AutoGrow) Input {
    var next = input;
    next.look.multiline = true;
    next.grow = grow;
    return next;
}

/// A text area with the count of its code points below it. Newlines count as one each.
pub fn counter(input: Input, count: text_input.CharacterCount) Input {
    var next = input;
    next.look.multiline = true;
    next.count = count;
    return next;
}

/// Draw the input in this frame. Tab reaches it and leaves it; Escape drops a selection.
pub fn show(input: Input, ctx: *Context, src: SourceLocation) Error!text_input.InputResult {
    return text_input.show(input, ctx, src);
}

/// The frame slot of an element input: the buffer is a window ref, not a stored pointer.
const Slot = struct {
    buffer_ref: elements.ViewIndex,
    input: Input,
};

/// The input as an element of a tree. The element's tag, label, role, type style, size,
/// tab index, disabled flag and tooltip apply.
pub fn element(input: Input) elements.Element {
    const buffer = input.target orelse unreachable; // `value` sets the target.
    const window = elements.active_window();
    const ref = window.add_ref(buffer) orelse return .none;
    var stored = input;
    stored.target = null;
    const index = window.alloc_slot(Slot, .{ .buffer_ref = ref, .input = stored }) orelse
        return .none;
    return elements.widget(.{ .lower = lower, .data = index });
}

fn lower(ctx: *Context, window: *elements.Window, id: Id, node: elements.Element) Error!void {
    const meta = window.meta_of(node);
    const slot = window.get_slot(Slot, window.widget_of(node).data).*;
    var input = slot.input.value(window.ref_of(TextBuffer, slot.buffer_ref));
    const look = &input.look;
    look.key = .{ .number = @backingInt(id) };
    look.tag = meta.tag;
    // The element form names the input by its label only, not by its placeholder.
    look.accessible_label = if (meta.label.len > 0) meta.label else look.accessible_label orelse "";
    if (meta.role_set) look.role = meta.role;
    if (meta.type_style != .normal) look.type_style = meta.type_style;
    if (meta.width != .fit) look.width = meta.width;
    if (meta.height != .fit) look.height = meta.height;
    look.disabled = look.disabled or meta.disabled;
    if (meta.tab_index != 0) look.tab_index = meta.tab_index;
    const result = try input.show(ctx, @src());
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
