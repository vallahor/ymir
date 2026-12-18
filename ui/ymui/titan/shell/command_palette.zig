//! A searchable command dialog. Return command indices; the caller runs the actions.
const std = @import("std");

const context = @import("ymui").context;
const dialog = @import("../overlays/dialog.zig");
const TextField = @import("../controls/text_field.zig");
const lists = @import("../layout/List.zig");
const element = @import("ymui").element;
const event = @import("ymui").event;
const KeyHint = @import("../controls/key_hint.zig");
const Button = @import("../controls/kit_button.zig");
const id_file = @import("ymui").id;
const Context = context.Context;
const Error = context.Error;
const assert = std.debug.assert;

pub const COMMANDS_MAX = 1024;
pub const QUERY_BYTES_MAX = 96;
pub const LABEL_BYTES_MAX = 1024;
const ROWS_MAX = 2 * COMMANDS_MAX;

pub const Command = struct {
    label: []const u8,
    detail: []const u8 = "",
    shortcut: []const u8 = "",
    tag: []const u8 = "",
    group: ?u16 = null,
    /// A child names a root command's index. Nesting stops after one level.
    parent: ?u32 = null,
    kind: enum { action, level } = .action,
    disabled: bool = false,
};

pub const Match = enum { subsequence, word_start, prefix, exact };

/// ASCII letters match without case. A non-ASCII character matches as a whole UTF-8 sequence.
pub fn match(label: []const u8, query: []const u8) ?Match {
    assert(label.len <= LABEL_BYTES_MAX);
    assert(query.len <= QUERY_BYTES_MAX);
    if (query.len == 0) return .prefix;
    if (query.len > label.len) return null;
    if (std.ascii.eqlIgnoreCase(label[0..query.len], query)) {
        return if (label.len == query.len) .exact else .prefix;
    }
    for (1..label.len - query.len + 1) |at| {
        const start = switch (label[at - 1]) {
            ' ', '\t', '/', '_', '-', '.', ':', '(' => true,
            else => false,
        };
        if (start and std.ascii.eqlIgnoreCase(label[at..][0..query.len], query)) {
            return .word_start;
        }
    }
    var pending = query;
    var text = label;
    for (0..label.len) |_| {
        if (text.len == 0) break;
        const char = leading_character(text);
        const wanted = leading_character(pending);
        if (std.ascii.eqlIgnoreCase(char, wanted)) {
            pending = pending[wanted.len..];
            if (pending.len == 0) return .subsequence;
        }
        text = text[char.len..];
    }
    return null;
}

fn leading_character(text: []const u8) []const u8 {
    assert(text.len > 0);
    const length = std.unicode.utf8ByteSequenceLength(text[0]) catch 1;
    return text[0..@min(length, text.len)];
}

/// Stable order within each tier: exact, prefix, word start, then subsequence.
/// Empty search returns the commands of this level in caller order.
pub fn rank(
    commands: []const Command,
    parent: ?u32,
    query: []const u8,
    buffer: *[COMMANDS_MAX]u32,
) []const u32 {
    assert(commands.len <= COMMANDS_MAX);
    assert(query.len <= QUERY_BYTES_MAX);
    var matches: [COMMANDS_MAX]?Match = undefined;
    for (commands, 0..) |entry, index| {
        matches[index] = if (entry.parent == parent) match(entry.label, query) else null;
    }
    var count: u32 = 0;
    for ([_]Match{ .exact, .prefix, .word_start, .subsequence }) |tier| {
        for (matches[0..commands.len], 0..) |kind, index| {
            if (kind == tier) {
                buffer[count] = @intCast(index);
                count += 1;
            }
        }
    }
    return buffer[0..count];
}

pub const State = struct {
    bytes: [QUERY_BYTES_MAX]u8 = undefined,
    len: u32 = 0,
    parent: ?u32 = null,
    selected: ?u32 = null,
    root_bytes: [QUERY_BYTES_MAX]u8 = undefined,
    root_len: u32 = 0,
    root_selected: ?u32 = null,
    reset_caret: bool = false,

    pub fn query(state: *const State) []const u8 {
        assert(state.len <= QUERY_BYTES_MAX);
        return state.bytes[0..state.len];
    }

    fn enter(state: *State, index: u32) void {
        assert(state.parent == null);
        state.root_len = state.len;
        @memcpy(state.root_bytes[0..state.root_len], state.query());
        state.root_selected = state.selected;
        state.parent = index;
        state.selected = null;
        state.len = 0;
        state.reset_caret = true;
    }

    fn back(state: *State) void {
        assert(state.root_len <= QUERY_BYTES_MAX);
        state.parent = null;
        state.selected = state.root_selected;
        state.len = state.root_len;
        @memcpy(state.bytes[0..state.len], state.root_bytes[0..state.root_len]);
        state.reset_caret = true;
    }
};

pub const Options = struct {
    key: id_file.Key = .none,
    tag: []const u8 = "",
    disabled: bool = false,
    tab_index: u16 = 0,
    width: ?f32 = null,
    rows: u16 = 7,
    title: []const u8 = "Commands",
    placeholder: []const u8 = "Search commands",
    search_tag: []const u8 = "",
    back_tag: []const u8 = "",
    groups: []const []const u8 = &.{},
    /// Opt in if this palette owns the global Ctrl/Super+K shortcut.
    open_on_shortcut: bool = false,
};

pub const Result = struct {
    picked: ?u32 = null,
    opened_level: ?u32 = null,
    backed: bool = false,
    closed: bool = false,
};

/// Call while closed too, so the dialog can return focus to its opener.
pub fn command_palette(
    ctx: *Context,
    src: std.lang.SourceLocation,
    open: *bool,
    state: *State,
    commands: []const Command,
    options: Options,
) Error!Result {
    assert(commands.len <= COMMANDS_MAX);
    assert(options.groups.len <= COMMANDS_MAX);
    assert(options.rows > 0);
    assert(options.rows <= lists.WINDOW_ROWS_MAX);
    if (!open.* and !options.disabled and options.open_on_shortcut and ctx.layer == .page) {
        open.* = take_shortcut(ctx);
    }
    if (state.parent) |parent| {
        if (parent >= commands.len or commands[parent].kind != .level or
            commands[parent].parent != null) state.back();
    }
    const title = if (state.parent) |index| commands[index].label else options.title;
    const escape = if (open.* and state.parent != null) pending_escape(ctx) else null;
    const frame = dialog.Dialog.new()
        .key(options.key)
        .tag(options.tag)
        .disabled(options.disabled)
        .tab_index(options.tab_index)
        .width(options.width)
        .title(title)
        .close_on_escape(state.parent == null);
    const modal = try frame.begin(ctx, src, open);
    const card = modal.card orelse {
        if (modal.closed != null) state.* = .{};
        return .{ .closed = modal.closed != null };
    };
    defer frame.end(ctx);
    var result: Result = .{};
    if (state.parent != null) {
        const back = if (escape) |key| key.handled else false;
        if (back or try Button.draw(ctx, @src(), "Back", .{
            .tag = options.back_tag,
            .tab_index = options.tab_index,
            .variant = .subtle,
            .icon = .chevron_left,
        })) {
            state.back();
            result.backed = true;
            ctx.focus = card;
            ctx.refresh(src);
        }
    }
    const search = try search_input(ctx, state, options, card);
    if (search.changed) state.selected = null;
    const picked = try command_rows(ctx, commands, state, options, search);
    if (picked) |index| {
        const entry = commands[index];
        if (entry.kind == .level) {
            assert(state.parent == null);
            state.enter(index);
            result.opened_level = index;
        } else {
            result.picked = index;
            result.closed = true;
            open.* = false;
            state.* = .{};
        }
        ctx.refresh(src);
    }
    return result;
}

fn take_shortcut(ctx: *Context) bool {
    const events = ctx.frame_events();
    assert(events.len <= ctx.options.events_max);
    for (events) |*input_event| {
        if (input_event.handled or input_event.data != .key) continue;
        const key = input_event.data.key;
        if (key.code != .codepoint or key.codepoint != 'k' or key.action != .press) continue;
        if (!key.mods.is_command()) continue;
        ctx.handle(input_event, @src());
        return true;
    }
    return false;
}

fn pending_escape(ctx: *Context) ?*event.Event {
    const events = ctx.frame_events();
    assert(events.len <= ctx.options.events_max);
    for (events) |*input_event| {
        if (input_event.handled or input_event.data != .key) continue;
        const key = input_event.data.key;
        if (key.code == .escape and key.mods.is_none()) return input_event;
    }
    return null;
}

fn search_input(
    ctx: *Context,
    state: *State,
    options: Options,
    card: id_file.Id,
) Error!TextField.Result {
    var buffer: TextField.TextBuffer = .{ .bytes = &state.bytes, .len = state.len };
    if (state.reset_caret) buffer.caret_to = state.len;
    const result = try TextField.new(.none).value(&buffer)
        .tag(options.search_tag)
        .placeholder(options.placeholder)
        .label(options.placeholder)
        .tab_index(options.tab_index)
        .focus(if (ctx.focus == card) true else null)
        .show(ctx, @src());
    state.len = buffer.len;
    state.reset_caret = false;
    return result;
}

const View = struct {
    data: [ROWS_MAX]lists.Row = undefined,
    indices: [ROWS_MAX]?u32 = undefined,
    count: u32 = 0,
    has_groups: bool = false,

    fn append(view: *View, row: lists.Row, index: ?u32) void {
        assert(view.count < ROWS_MAX);
        view.data[view.count] = row;
        view.indices[view.count] = index;
        view.count += 1;
    }
};

fn command_rows(
    ctx: *Context,
    commands: []const Command,
    state: *State,
    options: Options,
    search: TextField.Result,
) Error!?u32 {
    var buffer: [COMMANDS_MAX]u32 = undefined;
    const ranked = rank(commands, state.parent, state.query(), &buffer);
    var view: View = .{};
    var group: ?u16 = null;
    var first: ?u32 = null;
    var cursor: ?u32 = null;
    for (ranked) |index| {
        const entry = commands[index];
        assert(entry.kind != .level or entry.parent == null);
        if (entry.group != group) {
            if (entry.group) |next| {
                assert(next < options.groups.len);
                view.append(.{ .kind = .section, .label = options.groups[next] }, null);
                view.has_groups = true;
            } else if (group != null) view.append(.{ .kind = .section }, null);
            group = entry.group;
        }
        if (!entry.disabled) {
            if (first == null) first = view.count;
            if (state.selected == index) cursor = view.count;
        }
        view.append(.{ .label = entry.label, .tag = entry.tag, .disabled = entry.disabled }, index);
    }
    var selection: lists.Selection = .{};
    if (cursor orelse first) |at| selection.select_only(at);
    return draw_rows(ctx, &view, commands, state, &selection, search, options.rows);
}

fn draw_rows(
    ctx: *Context,
    view: *const View,
    commands: []const Command,
    state: *State,
    selection: *lists.Selection,
    search: TextField.Result,
    max_rows: u16,
) Error!?u32 {
    if (view.count == 0) {
        _ = try element.label(ctx, @src(), "No matching commands", .{ .color = .muted });
        state.selected = null;
        return null;
    }
    const rows = view.data[0..view.count];
    const options: lists.Options = .{
        .rows = @min(max_rows, @as(u16, @intCast(view.count))),
        .keyboard_owner = search.id,
        .type_ahead = false,
        .sticky_headers = view.has_groups,
        .force_reveal = search.changed or state.selected == null,
    };
    const opened = lists.begin(ctx, @src(), rows, selection, options);
    const window = opened catch |err| switch (err) {
        error.InvalidWidth, error.InvalidHeight, error.CacheFull, error.WindowFull => unreachable,
        else => |context_error| return context_error,
    };
    defer lists.end(ctx);
    var picked: ?u32 = null;
    for (window.first..window.end) |index| {
        const slot = try lists.row_begin(ctx, &window, rows, @intCast(index), selection, options);
        defer lists.row_end(ctx);
        const command_index = view.indices[index] orelse continue;
        try draw_command(ctx, commands[command_index], slot);
        if (slot.click != null) picked = command_index;
    }
    state.selected = if (selection.cursor) |at| view.indices[at] else null;
    if (search.submitted) return state.selected;
    return picked;
}

fn draw_command(ctx: *Context, entry: Command, slot: lists.RowSlot) Error!void {
    _ = try element.box_begin(ctx, @src(), .{
        .width = .grow,
        .align_y = .center,
        .gap = .sm,
        .clip_x = true,
    });
    {
        defer ctx.close();
        _ = try element.label(ctx, @src(), entry.label, .{ .color = slot.color, .wrap = .none });
        if (entry.detail.len > 0) _ = try element.label(ctx, @src(), entry.detail, .{
            .role = .small,
            .color = .muted,
            .wrap = .none,
        });
    }
    if (entry.shortcut.len > 0) try KeyHint.put(ctx, @src(), entry.shortcut, .{});
}

test {
    _ = @import("command_palette_test.zig");
}
