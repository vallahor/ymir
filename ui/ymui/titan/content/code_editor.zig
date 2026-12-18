//! CodeEditor: a virtual code view and editor over a `Rope`. It draws only the lines from
//! `first_line` to `first_line + visible_lines`: a gutter with the line number and the
//! diagnostic marker of each line, then the line text in runs cut at highlight spans, the
//! selection and the caret. The caller owns the rope and the `EditorState` (cursor, selection,
//! scroll and the undo history of edits); the editor reads keys only while it has focus.
//! Arrows, Home, End, Page Up and Page Down move the caret (Shift extends the selection), a
//! press places it, typed text, Enter, Backspace and Delete edit, Ctrl+Z and Ctrl+Shift+Z (or
//! Ctrl+Y) undo and redo. A frame with no edit allocates nothing: the line text goes through
//! one stack buffer and the ui copies it.

const std = @import("std");
const assert = std.debug.assert;
const ymui = @import("ymui");
const tokens = @import("../tokens/tokens.zig");
const recipe = @import("../recipe.zig");
const parts = @import("../parts.zig");
const ds = @import("../ds.zig");
const catalog = @import("../controls/catalog.zig");
const undo_history = @import("../base/undo_history.zig");
const Rope = @import("rope.zig");

/// The most bytes of one line that the editor draws; the rest of a longer line is cut.
pub const LINE_BYTES_MAX: u32 = 1024;
pub const VISIBLE_LINES_MAX: u32 = 256;
/// The most text runs of one line; past it the rest of the line is one run.
pub const RUNS_MAX: u32 = 48;
/// The most bytes (removed and inserted) of one undo entry; a larger edit clears the history.
pub const EDIT_BYTES_MAX: u32 = 256;
pub const HISTORY_CAPACITY: u32 = 64;

/// An edit that could not happen: no memory, or a text over `Rope.BYTES_MAX`.
pub const EditError = std.mem.Allocator.Error || error{TooLarge};
pub const Error = parts.Error || EditError || error{CapacityExceeded};

/// The severity of a diagnostic; `error_diag` because `error` is a keyword.
pub const Severity = enum(u8) {
    error_diag,
    warning,
    info,
    hint,

    pub fn marker(severity: Severity) []const u8 {
        return switch (severity) {
            .error_diag => "E",
            .warning => "W",
            .info => "I",
            .hint => "H",
        };
    }
};

/// A diagnostic on one line. A slice of them is sorted by `line`.
pub const Diagnostic = struct {
    line: u32,
    severity: Severity,
    message: []const u8 = "",
};

pub const HighlightKind = enum(u8) {
    plain,
    keyword,
    string,
    comment,
    number,
    type_name,
    function,
    punctuation,
};

/// A highlighted byte range of the document. A slice of spans is sorted by `start`, the spans
/// do not overlap and their edges are codepoint boundaries. After an edit the highlighter
/// reads `Rope.take_dirty` and gives new spans for those lines on the next frame.
pub const Span = struct {
    start: u32,
    end: u32,
    kind: HighlightKind,
};

/// One undoable edit: the bytes `removed` at `offset` became the bytes `inserted`.
pub const Edit = struct {
    offset: u32 = 0,
    removed_len: u16 = 0,
    inserted_len: u16 = 0,
    bytes: [EDIT_BYTES_MAX]u8 = undefined,

    fn removed(edit: *const Edit) []const u8 {
        return edit.bytes[0..edit.removed_len];
    }

    fn inserted(edit: *const Edit) []const u8 {
        return edit.bytes[edit.removed_len..][0..edit.inserted_len];
    }
};

pub const History = undo_history.UndoHistory(Edit, HISTORY_CAPACITY);

/// The caret: `offset` moves, `anchor` holds the other end of the selection.
pub const Cursor = struct {
    offset: u32,
    anchor: u32,
    line: u32,
};

/// What one edit did to the document.
pub const Edited = struct {
    start: u32,
    removed: u32,
    inserted: u32,
    version: u64,
};

pub const EditorResponse = union(enum) {
    none,
    cursor_moved: Cursor,
    edited: Edited,
    /// The new first line.
    scrolled: u32,
};

/// The editor state across frames, owned by the caller next to its rope.
pub const EditorState = struct {
    cursor: u32 = 0,
    anchor: u32 = 0,
    first_line: u32 = 0,
    /// The column (in codepoints) that Up and Down keep across short lines.
    goal_column: ?u32 = null,
    history: History = .init(null),
    /// The rope version this state last saw; another value means the rope changed outside the
    /// editor and the history offsets no longer hold.
    rope_version: u64 = 0,
    /// The line boxes of the last frame, for a press that places the caret.
    shown_first: u32 = 0,
    shown_len: u32 = 0,
    line_ids: [VISIBLE_LINES_MAX]ymui.Id = undefined,
    content_ids: [VISIBLE_LINES_MAX]ymui.Id = undefined,

    pub fn selection(state: *const EditorState) Rope.ByteRange {
        return .{
            .start = @min(state.cursor, state.anchor),
            .end = @max(state.cursor, state.anchor),
        };
    }

    pub fn has_selection(state: *const EditorState) bool {
        return state.cursor != state.anchor;
    }
};

pub fn CodeEditor(comptime Spec: type) type {
    return struct {
        pub const Part = catalog.CodeEditorPart;
        pub const Variant = catalog.CodeEditorVariant;
        pub const Cx = ds.DsContext(Spec);
        pub const Overrides = parts.PartOverrides(Spec.ExtraColorRole, Part);
        pub const Slots = parts.PartSlots(Cx, Part);
        /// A multi-line text area: ymui names it a text field.
        pub const a11y_role: ymui.command.Semantic = .text_field;
        pub const diagnostic_role: ymui.command.Semantic = .status;
        pub const component_name = "code_editor";
        pub const Response = EditorResponse;

        pub const Options = struct {
            /// The accessible name of the editor.
            label: []const u8,
            rope: *Rope,
            state: *EditorState,
            /// Memory for edits; null makes the editor read-only.
            gpa: ?std.mem.Allocator = null,
            /// Sorted by line.
            diagnostics: []const Diagnostic = &.{},
            /// Sorted by start; see `Span`.
            highlights: []const Span = &.{},
            /// The lines drawn, and the step of Page Up and Page Down.
            visible_lines: u32 = 20,
            key: ymui.id.Key = .none,
            tag: []const u8 = "",
            variant: ?Variant = null,
            size: ?tokens.ControlSize = null,
            disabled: bool = false,
            overrides: Overrides = .{},
            slots: Slots = .{},
        };

        const Look = struct {
            variant: Variant,
            size: tokens.ControlSize,
            interaction: recipe.InteractionState,
        };

        pub fn show(
            cx: *Cx,
            src: std.builtin.SourceLocation,
            options: Options,
        ) Error!EditorResponse {
            const size = cx.control_size(options.size);
            const variant = options.variant orelse .standard;
            const disabled = options.disabled or cx.scope_disabled();
            const ui = cx.core.ui;
            const rope = options.rope;
            const state = options.state;
            const visible = @max(1, @min(options.visible_lines, VISIBLE_LINES_MAX));
            const id = try cx.core.make_id(src, options.key);
            const status = try cx.core.interact(src, id, disabled);
            clamp_state(rope, state);

            var response: EditorResponse = .none;
            if (!disabled) {
                if (status.pressed()) {
                    if (place_from_pointer(ui, rope, state)) |moved| response = moved;
                }
                const wheel = take_wheel(ui, id);
                if (wheel != 0) {
                    const scrolled = scroll_by(rope, state, wheel);
                    if (scrolled != .none) response = scrolled;
                }
                if (status.focused) {
                    const typed = try take_keys(ui, rope, state, options.gpa, visible);
                    if (typed != .none) response = typed;
                }
            }
            if (response == .cursor_moved or response == .edited) {
                reveal_cursor(rope, state, visible);
            }
            state.rope_version = rope.version;
            // The highlight spans of this frame were made for the text before the edit: their
            // offsets can fall inside a codepoint. Draw plain text now and again with new spans.
            var drawn = options;
            if (response == .edited) {
                drawn.highlights = &.{};
                ui.refresh(@src());
            }

            const interaction: recipe.InteractionState = .{
                .hovered = status.hovered,
                .focused = status.focused,
                .focus_visible = status.focus_visible,
                .disabled = disabled,
            };
            const look: Look = .{ .variant = variant, .size = size, .interaction = interaction };
            const root = resolve(cx, look, interaction, .root, &options.overrides);
            try cx.core.open_box(id, &root, .{
                .semantic = a11y_role,
                .accessible_label = options.label,
                .tag = options.tag,
                .state = interaction,
            });
            defer cx.core.close_box();
            cx.record(id, component_name, @tagName(variant), size, interaction, "root", &root);
            try cx.core.push_element_scope(id);
            defer cx.core.pop_element_scope(id);

            const first = state.first_line;
            const end = @min(rope.line_count(), first + visible);
            state.shown_first = first;
            state.shown_len = 0;
            var diagnostic_index = first_diagnostic(options.diagnostics, first);
            var line = first;
            while (line < end) : (line += 1) {
                const diagnostics = options.diagnostics;
                while (diagnostic_index < diagnostics.len and
                    diagnostics[diagnostic_index].line < line)
                {
                    diagnostic_index += 1;
                }
                var diagnostic: ?*const Diagnostic = null;
                if (diagnostic_index < diagnostics.len and
                    diagnostics[diagnostic_index].line == line)
                {
                    diagnostic = &diagnostics[diagnostic_index];
                }
                try draw_line(cx, look, &drawn, line, diagnostic);
            }
            return response;
        }

        fn draw_line(
            cx: *Cx,
            look: Look,
            options: *const Options,
            line: u32,
            diagnostic: ?*const Diagnostic,
        ) Error!void {
            const rope = options.rope;
            const state = options.state;
            const overrides = &options.overrides;
            const range = rope.line_byte_range(line) catch unreachable;
            const cursor_line = rope.line_of_byte(state.cursor) catch unreachable;
            var line_state = look.interaction;
            line_state.selected = cursor_line == line;
            const line_style = resolve(cx, look, line_state, .line, overrides);
            const line_id = try cx.core.open_part(@src(), .{ .number = line }, &line_style);
            defer cx.core.close_box();
            record(cx, look, line_id, line_state, "line", &line_style);

            const gutter = resolve(cx, look, line_state, .gutter, overrides);
            if (parts.slot_of(Cx, Part, &options.slots, .gutter)) |slot| {
                try slot.invoke(cx, .{ .part = .gutter, .style = &gutter, .state = line_state });
            } else {
                try draw_gutter(cx, look, overrides, line, line_state, &gutter, diagnostic);
            }

            const content = resolve(cx, look, line_state, .content, overrides);
            const content_id = try cx.core.open_part(@src(), .none, &content);
            defer cx.core.close_box();
            record(cx, look, content_id, line_state, "content", &content);
            if (state.shown_len < VISIBLE_LINES_MAX) {
                state.line_ids[state.shown_len] = line_id;
                state.content_ids[state.shown_len] = content_id;
                state.shown_len += 1;
            }
            if (parts.slot_of(Cx, Part, &options.slots, .content)) |slot| {
                try slot.invoke(cx, .{ .part = .content, .style = &content, .state = line_state });
                return;
            }

            var buffer: [LINE_BYTES_MAX]u8 = undefined;
            const shown_end = shown_line_end(rope, range);
            const text = rope.slice_into(range.start, shown_end, &buffer) catch unreachable;
            const has_caret = look.interaction.focused and cursor_line == line;
            const caret: ?u32 = if (has_caret) state.cursor else null;
            const selection = state.selection();
            const caret_style = resolve(cx, look, look.interaction, .caret, overrides);
            var selected_state = line_state;
            selected_state.selected = true;
            const selection_style = resolve(cx, look, selected_state, .selection, overrides);
            const highlights = options.highlights;
            var span_index = first_span(highlights, range.start);
            var at = range.start;
            var run: u32 = 0;
            var caret_drawn = false;
            while (at < shown_end) : (run += 1) {
                if (caret == at) {
                    try draw_caret(cx, look, &caret_style);
                    caret_drawn = true;
                }
                while (span_index < highlights.len and highlights[span_index].end <= at) {
                    span_index += 1;
                }
                var span: ?Span = null;
                if (span_index < highlights.len and highlights[span_index].start <= at) {
                    span = highlights[span_index];
                }
                var next = shown_end;
                if (run + 1 < RUNS_MAX) {
                    if (span) |inside| next = @min(next, inside.end);
                    if (span == null and span_index < highlights.len) {
                        next = @min(next, highlights[span_index].start);
                    }
                    if (selection.start > at) next = @min(next, selection.start);
                    if (selection.end > at) next = @min(next, selection.end);
                    if (caret) |offset| {
                        if (offset > at) next = @min(next, offset);
                    }
                }
                assert(next > at);
                const run_text = text[at - range.start .. next - range.start];
                const selected = at >= selection.start and at < selection.end;
                if (selected) {
                    const selected_id =
                        try cx.core.open_part(@src(), .{ .number = run }, &selection_style);
                    defer cx.core.close_box();
                    record(cx, look, selected_id, selected_state, "selection", &selection_style);
                    _ = try cx.core.text(@src(), .none, run_text, &selection_style);
                } else {
                    var run_style = content;
                    if (span) |inside| {
                        if (inside.kind != .plain) {
                            const role = highlight_color(inside.kind);
                            run_style.text_color = cx.theme.core.semantic.colors.get(role);
                        }
                    }
                    _ = try cx.core.text(@src(), .{ .number = run }, run_text, &run_style);
                }
                at = next;
            }
            if (caret != null and !caret_drawn) try draw_caret(cx, look, &caret_style);
        }

        fn draw_gutter(
            cx: *Cx,
            look: Look,
            overrides: *const Overrides,
            line: u32,
            line_state: recipe.InteractionState,
            gutter: *const recipe.ResolvedStyle,
            diagnostic: ?*const Diagnostic,
        ) Error!void {
            const gutter_id = try cx.core.open_part(@src(), .none, gutter);
            defer cx.core.close_box();
            record(cx, look, gutter_id, line_state, "gutter", gutter);
            var number_buffer: [12]u8 = undefined;
            const number = std.mem.print(&number_buffer, "{d}", .{line + 1}) catch unreachable;
            const number_style = resolve(cx, look, line_state, .line_number, overrides);
            const number_id = try cx.core.text(@src(), .none, number, &number_style);
            record(cx, look, number_id, line_state, "line_number", &number_style);
            const marker = resolve(cx, look, look.interaction, .diagnostic, overrides);
            const found = diagnostic orelse {
                // A blank marker keeps the gutter width on every line.
                _ = try cx.core.text(@src(), .none, " ", &marker);
                return;
            };
            var marked = marker;
            marked.text_color = cx.theme.core.semantic.colors.get(severity_color(found.severity));
            const marker_id = try cx.core.make_id(@src(), .none);
            try cx.core.open_box(marker_id, &marked, .{
                .semantic = diagnostic_role,
                .accessible_label = found.message,
                .state = look.interaction,
            });
            defer cx.core.close_box();
            record(cx, look, marker_id, look.interaction, "diagnostic", &marked);
            _ = try cx.core.text(@src(), .none, found.severity.marker(), &marked);
        }

        fn draw_caret(cx: *Cx, look: Look, style: *const recipe.ResolvedStyle) Error!void {
            const caret_id = try cx.core.open_part(@src(), .none, style);
            cx.core.close_box();
            record(cx, look, caret_id, look.interaction, "caret", style);
        }

        fn record(
            cx: *Cx,
            look: Look,
            id: ymui.Id,
            interaction: recipe.InteractionState,
            part: []const u8,
            style: *const recipe.ResolvedStyle,
        ) void {
            const variant = @tagName(look.variant);
            cx.record(id, component_name, variant, look.size, interaction, part, style);
        }

        fn resolve(
            cx: *Cx,
            look: Look,
            interaction: recipe.InteractionState,
            part: Part,
            overrides: *const Overrides,
        ) recipe.ResolvedStyle {
            const caller = parts.patch_of(Spec.ExtraColorRole, Part, overrides, part);
            return cx.resolve(
                Spec.CodeEditorRecipe,
                &cx.theme.code_editor,
                &cx.theme.recipes.code_editor,
                look.variant,
                look.size,
                interaction,
                part,
                caller,
            );
        }
    };
}

fn severity_color(severity: Severity) tokens.ColorRole {
    return switch (severity) {
        .error_diag => .danger_fg,
        .warning => .warning_fg,
        .info => .info_icon,
        .hint => .ink_muted,
    };
}

fn highlight_color(kind: HighlightKind) tokens.ColorRole {
    return switch (kind) {
        .plain => .ink,
        .keyword => .accent_fg,
        .string => .success_fg,
        .comment => .ink_muted,
        .number => .warning_fg,
        .type_name => .info_icon,
        .function => .accent_fg,
        .punctuation => .ink_faint,
    };
}

/// The end of the drawn part of a line: at most `LINE_BYTES_MAX` bytes, at a boundary.
fn shown_line_end(rope: *const Rope, range: Rope.ByteRange) u32 {
    if (range.end - range.start <= LINE_BYTES_MAX) return range.end;
    return boundary_at_or_before(rope, range.start + LINE_BYTES_MAX);
}

fn first_diagnostic(diagnostics: []const Diagnostic, line: u32) usize {
    var low: usize = 0;
    var high: usize = diagnostics.len;
    while (low < high) {
        const middle = low + (high - low) / 2;
        if (diagnostics[middle].line < line) low = middle + 1 else high = middle;
    }
    return low;
}

fn first_span(spans: []const Span, offset: u32) usize {
    var low: usize = 0;
    var high: usize = spans.len;
    while (low < high) {
        const middle = low + (high - low) / 2;
        if (spans[middle].end <= offset) low = middle + 1 else high = middle;
    }
    return low;
}

/// Keeps the cursor, the anchor and the first line inside a rope that changed outside, and
/// drops the history whose offsets were for the old text.
fn clamp_state(rope: *const Rope, state: *EditorState) void {
    if (state.rope_version != rope.version) {
        state.history.clear();
        state.goal_column = null;
        state.rope_version = rope.version;
    }
    const len = rope.byte_len();
    state.cursor = boundary_at_or_before(rope, @min(state.cursor, len));
    state.anchor = boundary_at_or_before(rope, @min(state.anchor, len));
    state.first_line = @min(state.first_line, rope.line_count() - 1);
}

fn boundary_at_or_before(rope: *const Rope, offset: u32) u32 {
    var at = offset;
    for (0..3) |_| {
        if (rope.is_char_boundary(at)) break;
        at -= 1;
    }
    assert(rope.is_char_boundary(at));
    return at;
}

/// The codepoints from the start of the line to `offset`, at most `LINE_BYTES_MAX`.
pub fn column_of(rope: *const Rope, offset: u32) u32 {
    const line = rope.line_of_byte(offset) catch unreachable;
    const start = rope.line_start(line) catch unreachable;
    var column: u32 = 0;
    var at = offset;
    while (at > start and column < LINE_BYTES_MAX) : (column += 1) at = rope.prev_boundary(at);
    return column;
}

/// The offset of `column` in `line`, or the line end when the line is shorter.
pub fn offset_at_column(rope: *const Rope, line: u32, column: u32) u32 {
    const range = rope.line_byte_range(line) catch unreachable;
    var at = range.start;
    var step: u32 = 0;
    while (step < column and at < range.end and step < LINE_BYTES_MAX) : (step += 1) {
        at = rope.next_boundary(at);
    }
    return at;
}

fn cursor_of(rope: *const Rope, state: *const EditorState) Cursor {
    return .{
        .offset = state.cursor,
        .anchor = state.anchor,
        .line = rope.line_of_byte(state.cursor) catch unreachable,
    };
}

/// Scrolls so the cursor line is among the drawn lines.
fn reveal_cursor(rope: *const Rope, state: *EditorState, visible: u32) void {
    const line = rope.line_of_byte(state.cursor) catch unreachable;
    if (line < state.first_line) state.first_line = line;
    if (line >= state.first_line + visible) state.first_line = line + 1 - visible;
    assert(line >= state.first_line and line < state.first_line + visible);
}

fn scroll_by(rope: *const Rope, state: *EditorState, lines: i32) EditorResponse {
    const last: i64 = rope.line_count() - 1;
    const target = std.math.clamp(@as(i64, state.first_line) + lines, 0, last);
    const first: u32 = @intCast(target);
    if (first == state.first_line) return .none;
    state.first_line = first;
    return .{ .scrolled = first };
}

/// Takes the wheel events while the pointer is over the editor box: the lines to scroll, with
/// the sign the data grid uses (a negative `delta.y` moves the first line down the text).
fn take_wheel(ui: *ymui.Context, id: ymui.Id) i32 {
    const box = ui.box_of(id) orelse return 0;
    if (!ui.pointer_in(box)) return 0;
    var lines: f32 = 0;
    for (ui.frame_events()) |*event| {
        if (event.handled) continue;
        switch (event.data) {
            .wheel => |wheel| {
                ui.handle(event, @src());
                if (!std.math.isFinite(wheel.delta.y)) continue;
                lines -= wheel.delta.y;
            },
            else => {},
        }
    }
    const limit: f32 = 1 << 20;
    return @intFromFloat(std.math.clamp(@round(lines), -limit, limit));
}

/// Places the caret at the pointer, from the line boxes of the last frame. Text is taken as
/// monospace: the column is the pointer share of the line text width.
fn place_from_pointer(ui: *ymui.Context, rope: *const Rope, state: *EditorState) ?EditorResponse {
    const point = ui.pointer_position;
    for (0..state.shown_len) |index| {
        const box = ui.box_of(state.line_ids[index]) orelse continue;
        if (point.y < box.y or point.y >= box.y + box.height) continue;
        const line = state.shown_first + @as(u32, @intCast(index));
        if (line >= rope.line_count()) return null;
        const range = rope.line_byte_range(line) catch unreachable;
        const chars = column_of(rope, shown_line_end(rope, range));
        var column: u32 = 0;
        if (ui.box_of(state.content_ids[index])) |content| {
            if (content.width > 0 and point.x > content.x) {
                const share = (point.x - content.x) / content.width;
                const estimate: f32 = @round(share * @as(f32, @floatFromInt(chars)));
                column = @min(chars, @as(u32, @intFromFloat(@max(0, estimate))));
            }
        }
        state.cursor = offset_at_column(rope, line, column);
        state.anchor = state.cursor;
        state.goal_column = null;
        return .{ .cursor_moved = cursor_of(rope, state) };
    }
    return null;
}

fn take_keys(
    ui: *ymui.Context,
    rope: *Rope,
    state: *EditorState,
    gpa: ?std.mem.Allocator,
    visible: u32,
) EditError!EditorResponse {
    var response: EditorResponse = .none;
    for (ui.frame_events()) |*event| {
        if (event.handled) continue;
        const key = switch (event.data) {
            .key => |key| key,
            else => continue,
        };
        const taken = try apply_key(rope, state, gpa, visible, key, ui.event_text(key.text));
        const result = taken orelse continue;
        ui.handle(event, @src());
        if (response != .edited) response = result;
        if (result == .edited) response = result;
    }
    return response;
}

/// What `key` does to the editor; null when the editor does not take it.
pub fn apply_key(
    rope: *Rope,
    state: *EditorState,
    gpa: ?std.mem.Allocator,
    visible: u32,
    key: ymui.event.Key,
    text: []const u8,
) EditError!?EditorResponse {
    const command = key.mods.ctrl or key.mods.super;
    switch (key.code) {
        .left, .right, .up, .down, .home, .end, .page_up, .page_down => {
            move(rope, state, key.code, command, key.mods.shift, visible);
            if (!key.mods.shift) state.anchor = state.cursor;
            return .{ .cursor_moved = cursor_of(rope, state) };
        },
        .backspace, .delete => {
            const memory = gpa orelse return null;
            return try erase(rope, state, memory, key.code == .delete);
        },
        .enter => {
            if (command) return null;
            const memory = gpa orelse return null;
            return try replace_selection(rope, state, memory, "\n");
        },
        .codepoint => {
            if (command) {
                switch (key.codepoint) {
                    'a' => {
                        state.anchor = 0;
                        state.cursor = rope.byte_len();
                        return .{ .cursor_moved = cursor_of(rope, state) };
                    },
                    'z' => {
                        const memory = gpa orelse return null;
                        if (key.mods.shift) return try redo(rope, state, memory);
                        return try undo(rope, state, memory);
                    },
                    'y' => {
                        const memory = gpa orelse return null;
                        return try redo(rope, state, memory);
                    },
                    else => return null,
                }
            }
            if (text.len == 0) return null;
            const memory = gpa orelse return null;
            return try replace_selection(rope, state, memory, text);
        },
        else => return null,
    }
}

fn move(
    rope: *const Rope,
    state: *EditorState,
    code: ymui.event.KeyCode,
    command: bool,
    shift: bool,
    visible: u32,
) void {
    const len = rope.byte_len();
    const line = rope.line_of_byte(state.cursor) catch unreachable;
    switch (code) {
        .left => {
            state.goal_column = null;
            if (!shift and state.has_selection()) {
                state.cursor = state.selection().start;
            } else if (state.cursor > 0) {
                state.cursor = rope.prev_boundary(state.cursor);
            }
        },
        .right => {
            state.goal_column = null;
            if (!shift and state.has_selection()) {
                state.cursor = state.selection().end;
            } else if (state.cursor < len) {
                state.cursor = rope.next_boundary(state.cursor);
            }
        },
        .home => {
            state.goal_column = null;
            state.cursor = if (command) 0 else rope.line_start(line) catch unreachable;
        },
        .end => {
            state.goal_column = null;
            const range = rope.line_byte_range(line) catch unreachable;
            state.cursor = if (command) len else range.end;
        },
        .up, .down, .page_up, .page_down => {
            const goal = state.goal_column orelse column_of(rope, state.cursor);
            state.goal_column = goal;
            const last = rope.line_count() - 1;
            const step: u32 = if (code == .up or code == .down) 1 else visible;
            const backward = code == .up or code == .page_up;
            const target = if (backward) line -| step else @min(last, line + step);
            state.cursor = offset_at_column(rope, target, goal);
        },
        else => unreachable,
    }
}

fn replace_selection(
    rope: *Rope,
    state: *EditorState,
    gpa: std.mem.Allocator,
    text: []const u8,
) EditError!?EditorResponse {
    const selection = state.selection();
    const edited = try replace(rope, state, gpa, selection.start, selection.end, text) orelse
        return null;
    return .{ .edited = edited };
}

fn erase(
    rope: *Rope,
    state: *EditorState,
    gpa: std.mem.Allocator,
    forward: bool,
) EditError!?EditorResponse {
    if (state.has_selection()) return replace_selection(rope, state, gpa, "");
    var start = state.cursor;
    var end = state.cursor;
    if (forward) {
        if (end == rope.byte_len()) return null;
        end = rope.next_boundary(end);
    } else {
        if (start == 0) return null;
        start = rope.prev_boundary(start);
    }
    const edited = try replace(rope, state, gpa, start, end, "") orelse return null;
    return .{ .edited = edited };
}

/// Replaces bytes `start` to `end` with `text` and records the edit; null for text that is not
/// UTF-8.
fn replace(
    rope: *Rope,
    state: *EditorState,
    gpa: std.mem.Allocator,
    start: u32,
    end: u32,
    text: []const u8,
) EditError!?Edited {
    assert(start <= end);
    const removed_len = end - start;
    var entry: Edit = .{ .offset = start };
    const recorded = removed_len + text.len <= EDIT_BYTES_MAX;
    if (recorded) {
        _ = rope.slice_into(start, end, entry.bytes[0..removed_len]) catch unreachable;
        entry.removed_len = @intCast(removed_len);
        entry.inserted_len = @intCast(text.len);
        @memcpy(entry.bytes[removed_len..][0..text.len], text);
    }
    // Insert first: it is the step that can fail, and the delete after it cannot.
    if (!try insert_text(rope, gpa, end, text)) return null;
    rope.delete(start, end) catch unreachable;
    if (!recorded) {
        state.history.clear();
    } else if (!extend_newest(&state.history, &entry)) {
        _ = state.history.push(entry, 0);
    }
    const inserted: u32 = @intCast(text.len);
    state.cursor = start + inserted;
    state.anchor = state.cursor;
    state.goal_column = null;
    return .{
        .start = start,
        .removed = removed_len,
        .inserted = inserted,
        .version = rope.version,
    };
}

/// Typing right after the newest typed text extends that entry: a typed word is one undo step.
fn extend_newest(history: *History, entry: *const Edit) bool {
    if (entry.removed_len != 0) return false;
    if (std.mem.findScalar(u8, entry.inserted(), '\n') != null) return false;
    const newest = history.newest() orelse return false;
    if (newest.inserted_len == 0) return false;
    if (newest.offset + newest.inserted_len != entry.offset) return false;
    if (std.mem.findScalar(u8, newest.inserted(), '\n') != null) return false;
    const total = @as(u32, newest.removed_len) + newest.inserted_len + entry.inserted_len;
    if (total > EDIT_BYTES_MAX) return false;
    const at = @as(u32, newest.removed_len) + newest.inserted_len;
    @memcpy(newest.bytes[at..][0..entry.inserted_len], entry.inserted());
    newest.inserted_len += entry.inserted_len;
    return true;
}

/// Inserts `text`; false for text that is not UTF-8.
fn insert_text(rope: *Rope, gpa: std.mem.Allocator, offset: u32, text: []const u8) EditError!bool {
    rope.insert(gpa, offset, text) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.TooLarge => return error.TooLarge,
        error.InvalidUtf8 => return false,
        error.OutOfBounds, error.NotCharBoundary => unreachable,
    };
    return true;
}

fn undo(rope: *Rope, state: *EditorState, gpa: std.mem.Allocator) EditError!?EditorResponse {
    const entry = state.history.step_back() orelse return null;
    errdefer _ = state.history.step_forward();
    const inserted_end = entry.offset + entry.inserted_len;
    if (!try insert_text(rope, gpa, inserted_end, entry.removed())) unreachable;
    rope.delete(entry.offset, inserted_end) catch unreachable;
    state.cursor = entry.offset + entry.removed_len;
    state.anchor = state.cursor;
    state.goal_column = null;
    return .{ .edited = .{
        .start = entry.offset,
        .removed = entry.inserted_len,
        .inserted = entry.removed_len,
        .version = rope.version,
    } };
}

fn redo(rope: *Rope, state: *EditorState, gpa: std.mem.Allocator) EditError!?EditorResponse {
    const entry = state.history.step_forward() orelse return null;
    errdefer _ = state.history.step_back();
    const removed_end = entry.offset + entry.removed_len;
    if (!try insert_text(rope, gpa, removed_end, entry.inserted())) unreachable;
    rope.delete(entry.offset, removed_end) catch unreachable;
    state.cursor = entry.offset + entry.inserted_len;
    state.anchor = state.cursor;
    state.goal_column = null;
    return .{ .edited = .{
        .start = entry.offset,
        .removed = entry.removed_len,
        .inserted = entry.inserted_len,
        .version = rope.version,
    } };
}

const testing = std.testing;

fn press(code: ymui.event.KeyCode, mods: ymui.event.Modifiers) ymui.event.Key {
    return .{ .code = code, .mods = mods };
}

fn expect_text(rope: *const Rope, expected: []const u8) !void {
    var out: [64]u8 = undefined;
    try testing.expectEqualStrings(expected, try rope.slice_into(0, rope.byte_len(), &out));
}

test "titan: code editor keys move, edit, undo and redo over a rope" {
    const gpa = testing.allocator;
    var rope: Rope = try .from_text(gpa, "fn main() {\n    return;\n}\n");
    defer rope.deinit(gpa);
    var state: EditorState = .{};
    const typed: ymui.event.Key = .{ .code = .codepoint, .codepoint = 'x' };
    _ = try apply_key(&rope, &state, gpa, 10, press(.down, .none), "");
    try testing.expectEqual(12, state.cursor);
    _ = try apply_key(&rope, &state, gpa, 10, press(.end, .none), "");
    try testing.expectEqual(23, state.cursor);
    _ = try apply_key(&rope, &state, gpa, 10, typed, "x");
    _ = try apply_key(&rope, &state, gpa, 10, typed, "y");
    var out: [64]u8 = undefined;
    const line = try rope.line_byte_range(1);
    const second = try rope.slice_into(line.start, line.end, &out);
    try testing.expectEqualStrings("    return;xy", second);
    // Two typed codepoints are one undo step.
    try testing.expectEqual(1, state.history.undo_count());
    _ = try apply_key(&rope, &state, gpa, 10, press(.home, .{ .shift = true }), "");
    try testing.expectEqual(Rope.ByteRange{ .start = 12, .end = 25 }, state.selection());
    const edited = (try apply_key(&rope, &state, gpa, 10, press(.backspace, .none), "")).?;
    try testing.expectEqual(13, edited.edited.removed);
    try testing.expectEqual(3, rope.line_count() - 1);
    const undo_key: ymui.event.Key = .{
        .code = .codepoint,
        .codepoint = 'z',
        .mods = .{ .ctrl = true },
    };
    _ = try apply_key(&rope, &state, gpa, 10, undo_key, "");
    try expect_text(&rope, "fn main() {\n    return;xy\n}\n");
    _ = try apply_key(&rope, &state, gpa, 10, undo_key, "");
    try expect_text(&rope, "fn main() {\n    return;\n}\n");
    const redo_key: ymui.event.Key = .{
        .code = .codepoint,
        .codepoint = 'y',
        .mods = .{ .ctrl = true },
    };
    _ = try apply_key(&rope, &state, gpa, 10, redo_key, "");
    _ = try apply_key(&rope, &state, gpa, 10, redo_key, "");
    try expect_text(&rope, "fn main() {\n\n}\n");
    // Read-only without memory: an edit key is not taken.
    try testing.expectEqual(null, try apply_key(&rope, &state, null, 10, typed, "x"));
}

test "titan: code editor keeps the goal column and steps over multibyte codepoints" {
    const gpa = testing.allocator;
    var rope: Rope = try .from_text(gpa, "日本語abc\nx\nαβγδε");
    defer rope.deinit(gpa);
    var state: EditorState = .{};
    for (0..4) |_| _ = try apply_key(&rope, &state, gpa, 10, press(.right, .none), "");
    try testing.expectEqual(10, state.cursor);
    try testing.expectEqual(4, column_of(&rope, state.cursor));
    _ = try apply_key(&rope, &state, gpa, 10, press(.down, .none), "");
    try testing.expectEqual(14, state.cursor);
    _ = try apply_key(&rope, &state, gpa, 10, press(.down, .none), "");
    try testing.expectEqual(4, column_of(&rope, state.cursor));
    try testing.expectEqual(15 + 8, state.cursor);
    _ = try apply_key(&rope, &state, gpa, 10, press(.page_up, .none), "");
    try testing.expectEqual(0, try rope.line_of_byte(state.cursor));
    _ = try apply_key(&rope, &state, gpa, 10, press(.end, .{ .ctrl = true }), "");
    try testing.expectEqual(rope.byte_len(), state.cursor);
    _ = try apply_key(&rope, &state, gpa, 10, press(.backspace, .none), "");
    try testing.expectEqual(rope.byte_len(), state.cursor);
    try testing.expect(rope.is_char_boundary(state.cursor));
}
test "titan: code editor drops its history when the rope changes outside it" {
    const gpa = testing.allocator;
    var rope: Rope = try .from_text(gpa, "abc\n");
    defer rope.deinit(gpa);
    var state: EditorState = .{};
    clamp_state(&rope, &state);
    _ = try apply_key(&rope, &state, gpa, 10, press(.end, .none), "");
    const typed: ymui.event.Key = .{ .code = .codepoint, .codepoint = 'x' };
    _ = try apply_key(&rope, &state, gpa, 10, typed, "xyz");
    state.rope_version = rope.version;
    try testing.expectEqual(1, state.history.undo_count());
    // The owner cuts the text under the editor: the typed entry no longer fits it.
    try rope.delete(0, 6);
    clamp_state(&rope, &state);
    try testing.expectEqual(0, state.history.undo_count());
    try testing.expectEqual(rope.byte_len(), state.cursor);
    const undo_key: ymui.event.Key = .{
        .code = .codepoint,
        .codepoint = 'z',
        .mods = .{ .ctrl = true },
    };
    try testing.expectEqual(null, try apply_key(&rope, &state, gpa, 10, undo_key, ""));
    try expect_text(&rope, "\n");
}
