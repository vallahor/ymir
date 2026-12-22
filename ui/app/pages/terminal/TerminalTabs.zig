//! The bounded terminal tab state, with input and screen text at the runtime boundary.
const TerminalTabs = @This();
const std = @import("std");
const titan = @import("titan");
const elements = titan.elements;
const div = elements.div;
const field_menu = @import("../../layouts/overlays/field_menu.zig");
const search = @import("../chat/timeline/timeline_find_index.zig");
const timeline_find = @import("../chat/timeline/timeline_find.zig");
const Error = titan.context.Error || Allocator.Error;
const Allocator = std.mem.Allocator;
pub const TABS_MAX = 3;
const INPUT_BYTES_MAX = 16 << 10;
const COLUMNS_MAX = 240;
const ROWS_MAX = 100;
pub const Id = enum(u32) { _ };
pub const Grid = struct { columns: u16, rows: u16 };
pub const Cursor = struct { column: u16, row: u16 };
pub const State = union(enum) {
    opening,
    restored,
    running,
    exited: u8,
    signaled: u8,
    failed,
};
pub const Find = struct {
    shown: bool = false,
    focus: bool = false,
    query: [search.QUERY_BYTES_MAX]u8 = undefined,
    len: u32 = 0,
    hits: [search.HITS_MAX]search.Hit = undefined,
    count: u32 = 0,
    current: u32 = 0,
    field: titan.Id = .none,

    pub fn query_text(find: *const Find) []const u8 {
        return find.query[0..find.len];
    }

    pub fn active_focus(find: *const Find, ctx: *const titan.Context) bool {
        return find.shown and (find.focus or (find.field != .none and ctx.focus == find.field));
    }

    pub fn sync(find: *Find, text: []const u8) void {
        find.count = 0;
        const query = find.query_text();
        if (!find.shown or query.len == 0 or text.len == 0) {
            find.current = 0;
            return;
        }
        var at: usize = 0;
        while (find.count < search.HITS_MAX) {
            const start = std.ascii.findIgnoreCasePos(text, at, query) orelse break;
            at = start + query.len;
            find.hits[find.count] = .{
                .row = .none,
                .start = @intCast(start),
                .end = @intCast(at),
            };
            find.count += 1;
        }
        if (find.count == 0) {
            find.current = 0;
        } else if (find.current >= find.count) {
            find.current = find.count - 1;
        }
    }

    fn step(find: *Find, ctx: *titan.Context, direction: i2) void {
        if (find.count == 0) return;
        const count: i64 = find.count;
        find.current = @intCast(@mod(@as(i64, find.current) + direction, count));
        ctx.refresh(@src());
    }

    fn close(find: *Find, ctx: *titan.Context, view: titan.Id) void {
        if (find.field != .none and ctx.focus == find.field) ctx.focus = view;
        find.shown = false;
        find.focus = false;
        find.field = .none;
        find.count = 0;
        find.current = 0;
        ctx.refresh(@src());
    }

    fn keys(find: *Find, ctx: *titan.Context) i2 {
        if (find.field == .none or ctx.focus != find.field) return 0;
        var direction: i2 = 0;
        for (ctx.frame_events()) |*event| {
            if (event.handled or event.data != .key) continue;
            const key = event.data.key;
            switch (key.code) {
                .escape => if (key.mods.is_none()) {
                    find.shown = false;
                } else continue,
                .enter => if (key.action != .press) {
                    continue;
                } else if (key.mods.is_none()) {
                    direction = 1;
                } else if (key.mods.eql(.{ .shift = true })) {
                    direction = -1;
                } else continue,
                .down => if (key.mods.is_none()) {
                    direction = 1;
                } else continue,
                .up => if (key.mods.is_none()) {
                    direction = -1;
                } else continue,
                else => continue,
            }
            ctx.handle(event, @src());
        }
        return direction;
    }

    /// True when the query or a step asks to show the current match.
    fn draw_bar(
        find: *Find,
        ctx: *titan.Context,
        text: []const u8,
        view: titan.Id,
    ) titan.context.Error!bool {
        if (!find.shown) return false;
        var direction = find.keys(ctx);
        if (!find.shown) {
            find.close(ctx, view);
            return false;
        }
        const pixels = ctx.metrics.unit == .pixel;
        const bar = try elements.open(ctx).begin_and_close(ctx, div().at(@src())
            .tag("terminal_find")
            .w(.grow)
            .items_center()
            .gap(.xs)
            .p(if (pixels) .xs else .none)
            .bg(if (pixels) .surface else .raised)
            .border(if (pixels) .thin else .none)
            .border_color(.border_focus)
            .rounded(.card));
        defer bar.end(ctx);
        const icon: titan.command.Icon = .oct_search;
        _ = try titan.label(ctx, @src(), icon.glyph(), .{ .icon = icon, .color = .faint });
        var buffer: titan.TextField.TextBuffer = .{ .bytes = &find.query, .len = find.len };
        const edited = try titan.TextField.new(.none).value(&buffer)
            .tag("terminal_find_query")
            .placeholder("Find in terminal")
            .placeholder_focused(true)
            .embedded(true)
            .height(.grow)
            .focus(if (find.focus) true else null)
            .show(ctx, @src());
        find.focus = false;
        find.field = edited.id;
        find.len = buffer.len;
        if (edited.changed) find.current = 0;
        find.sync(text);
        var bytes: [32]u8 = undefined;
        const count_text = std.mem.print(&bytes, "{d}/{d}{s}", .{
            find.current + 1,
            find.count,
            if (find.count >= search.HITS_MAX) "+" else "",
        }) catch unreachable;
        const label = if (find.len == 0) "" else if (find.count == 0) "No results" else count_text;
        if (label.len > 0) _ = try titan.label(ctx, @src(), label, .{
            .tag = "terminal_find_count",
            .role = .small,
            .color = if (find.count == 0) .danger else .muted,
            .wrap = .none,
        });
        const Button = struct { icon: titan.command.Icon, tag: []const u8, tip: []const u8 };
        const buttons = [_]Button{
            .{ .icon = .chevron_up, .tag = "terminal_find_up", .tip = "Previous match (⇧↩)" },
            .{ .icon = .chevron_down, .tag = "terminal_find_dn", .tip = "Next match (↩)" },
            .{ .icon = .close, .tag = "terminal_find_x", .tip = "Close (Esc)" },
        };
        var closed = false;
        for (buttons, 0..) |button, i| {
            const clicked = try titan.IconButton.button(ctx, @src(), button.icon, .{
                .key = .{ .number = i },
                .tag = button.tag,
                .tooltip_text = button.tip,
            });
            if (!clicked) continue;
            switch (i) {
                0 => direction = -1,
                1 => direction = 1,
                else => closed = true,
            }
        }
        if (closed) {
            find.close(ctx, view);
            return false;
        }
        if (edited.changed) ctx.refresh(@src());
        if (direction != 0) find.step(ctx, direction);
        return edited.changed or direction != 0;
    }
};

pub const Tab = struct {
    id: Id,
    grid: ?Grid = null,
    state: State = .opening,
    /// The lines that left the screen, then the lines of the screen.
    screen: ?[]const u8 = null,
    /// The count of lines in `screen` that are above the screen of the shell.
    history: u32 = 0,
    /// The first line in view after a scroll. Null follows the output.
    top: ?f32 = null,
    /// A row of the screen, not of the history.
    cursor: ?Cursor = null,
    input: std.ArrayList(u8) = .empty,
    input_lost: bool = false,
    view: titan.Id = .none,
    rows: titan.Id = .none,
    anchor: u32 = 0,
    caret: u32 = 0,
    menu: titan.components.EditMenu = .{},
    find: Find = .{},

    pub fn clear_selection(tab: *Tab) void {
        tab.anchor = 0;
        tab.caret = 0;
        tab.menu.close();
    }
    fn text(tab: *const Tab) []const u8 {
        return tab.screen orelse "";
    }

    /// The count of rows in view: the grid, less the rows that the find bar covers.
    fn rows_shown(tab: *const Tab, ctx: *titan.Context) u16 {
        const grid = tab.grid orelse return ROWS_MAX;
        const box = ctx.box_of(tab.rows) orelse return grid.rows;
        return grid_count(box.height, line_pitch(ctx), 1, grid.rows);
    }

    /// The first line in view while the terminal follows the output.
    fn last_top(tab: *const Tab, ctx: *titan.Context) u32 {
        if (tab.screen == null) return 0;
        const lines: u32 = @intCast(std.mem.countScalar(u8, tab.text(), '\n') + 1);
        return @max(@min(tab.history, lines - 1), lines -| tab.rows_shown(ctx));
    }

    fn first_line(tab: *const Tab, ctx: *titan.Context) u32 {
        const last = tab.last_top(ctx);
        const top = tab.top orelse return last;
        return @min(@as(u32, @intFromFloat(top)), last);
    }

    /// Moves the view by `delta` lines. At the end, the view follows the output again.
    fn scroll(tab: *Tab, ctx: *titan.Context, delta: f32) void {
        const last: f32 = @floatFromInt(tab.last_top(ctx));
        const top = @max(0, @min(tab.top orelse last, last) + delta);
        tab.top = if (top < last) top else null;
        ctx.refresh(@src());
    }

    /// Scrolls so that the current match is in view.
    fn reveal_match(tab: *Tab, ctx: *titan.Context) void {
        if (tab.find.count == 0) return;
        const start = tab.find.hits[tab.find.current].start;
        const line: u32 = @intCast(std.mem.countScalar(u8, tab.text()[0..start], '\n'));
        const first = tab.first_line(ctx);
        const shown = tab.rows_shown(ctx);
        if (line >= first and line < first + shown) return;
        const middle: f32 = @floatFromInt(line -| shown / 2);
        tab.scroll(ctx, middle - @as(f32, @floatFromInt(first)));
    }

    fn selection(tab: *const Tab) []const u8 {
        return tab.text()[@min(tab.anchor, tab.caret)..@max(tab.anchor, tab.caret)];
    }

    fn copy(tab: *const Tab, ctx: *titan.Context) Error!void {
        const bytes = tab.selection();
        if (bytes.len > 0) try ctx.copy(bytes);
    }

    fn accepts_input(tab: *const Tab) bool {
        return tab.state == .opening or tab.state == .running;
    }

    /// `bytes` for the pty, as typed; past `INPUT_BYTES_MAX` the input is lost.
    fn send(tab: *Tab, gpa: Allocator, bytes: []const u8) Allocator.Error!void {
        if (!tab.accepts_input()) return;
        if (bytes.len > 0) tab.top = null;
        if (bytes.len > INPUT_BYTES_MAX - tab.input.items.len) {
            tab.input_lost = true;
            return;
        }
        try tab.input.appendSlice(gpa, bytes);
    }

    /// Runs a row of the edit menu. The output is read-only: Cut is never enabled.
    fn edit(tab: *Tab, ctx: *titan.Context, gpa: Allocator, row: field_menu.Row) Error!void {
        switch (row) {
            .copy => try tab.copy(ctx),
            .paste => {
                var scratch: [INPUT_BYTES_MAX]u8 = undefined;
                // The same bytes as a paste event of the window.
                try tab.send(gpa, ctx.clipboard.read(&scratch) orelse return);
            },
            .select_all => {
                tab.anchor = 0;
                tab.caret = @intCast(tab.text().len);
            },
            .cut, .attach, .mention, .dictate, .clear => unreachable,
        }
        ctx.focus = tab.view;
    }

    fn deinit(tab: *Tab, gpa: Allocator) void {
        if (tab.screen) |screen| gpa.free(screen);
        tab.input.deinit(gpa);
        tab.* = undefined;
    }
};

available: bool = false,
slots: [TABS_MAX]?Tab = @splat(null),
selected: ?Id = null,
sequence: u32 = 0,

pub fn deinit(tabs: *TerminalTabs, gpa: Allocator) void {
    for (&tabs.slots) |*slot| if (slot.*) |*tab| tab.deinit(gpa);
    tabs.* = undefined;
}

pub fn open(tabs: *TerminalTabs) error{TerminalLimit}!void {
    for (&tabs.slots) |*slot| {
        if (slot.* != null) continue;
        tabs.sequence = std.math.add(u32, tabs.sequence, 1) catch return error.TerminalLimit;
        const id: Id = @fromBackingInt(tabs.sequence);
        slot.* = .{ .id = id };
        tabs.selected = id;
        return;
    }
    return error.TerminalLimit;
}

/// A saved terminal tab names a closed shell, never a process to start or reconnect to.
pub fn restore_tab(tabs: *TerminalTabs, number: u32) ?Id {
    if (number == 0 or number == std.math.maxInt(u32)) return null;
    const id: Id = @fromBackingInt(number);
    for (tabs.slots) |slot| if (slot) |tab| {
        if (tab.id == id) return id;
    };
    for (&tabs.slots) |*slot| {
        if (slot.* != null) continue;
        slot.* = .{ .id = id, .state = .restored };
        tabs.sequence = @max(tabs.sequence, number);
        return id;
    }
    return null;
}

/// Whether each slot holds a terminal: `create` then gives none.
pub fn full(tabs: *const TerminalTabs) bool {
    for (tabs.slots) |slot| if (slot == null) return false;
    return true;
}

pub fn latest(tabs: *const TerminalTabs) ?Id {
    var last: u32 = 0;
    for (tabs.slots) |slot| {
        if (slot) |tab| last = @max(last, @backingInt(tab.id));
    }
    return if (last != 0) @fromBackingInt(last) else null;
}

pub fn active(tabs: *TerminalTabs) ?*Tab {
    const id = tabs.selected orelse return null;
    for (&tabs.slots) |*slot| {
        if (slot.*) |*tab| if (tab.id == id) return tab;
    }
    unreachable;
}

/// Starts a new shell in the place of the active tab, whose shell ended. A new shell has a new
/// identity, so that the runtime releases the old process.
fn restart(tabs: *TerminalTabs, gpa: Allocator) void {
    const tab = tabs.active() orelse return;
    std.debug.assert(!tab.accepts_input());
    const number = std.math.add(u32, tabs.sequence, 1) catch return;
    const view = tab.view;
    tab.deinit(gpa);
    tabs.sequence = number;
    tab.* = .{ .id = @fromBackingInt(number), .view = view };
    tabs.selected = tab.id;
}

pub fn close(tabs: *TerminalTabs, gpa: Allocator, id: Id) void {
    for (&tabs.slots) |*slot| {
        if (slot.*) |*tab| {
            if (tab.id != id) continue;
            tab.deinit(gpa);
            slot.* = null;
            if (tabs.selected == id) tabs.selected = tabs.latest();
            return;
        }
    }
}

/// Scrolls the active terminal under the pointer while another pane has the keys.
pub fn take_wheel(tabs: *TerminalTabs, ctx: *titan.Context) void {
    const tab = tabs.active() orelse return;
    const target = ctx.target_of(tab.view) orelse return;
    for (ctx.frame_events()) |*event| {
        if (event.handled or event.data != .wheel) continue;
        const wheel = event.data.wheel;
        if (wheel.delta.y == 0 or ctx.match_point(wheel.position, target) != .yes) continue;
        tab.scroll(ctx, wheel.delta.y);
        ctx.handle(event, @src());
    }
}

pub fn input(tabs: *TerminalTabs, ctx: *titan.Context, gpa: Allocator) Error!void {
    const tab = tabs.active() orelse return;
    const target = ctx.target_of(tab.view) orelse return;
    if (tab.menu.open) {
        _ = tab.menu.take_input(ctx);
        return;
    }
    const find_focused = tab.find.active_focus(ctx);
    for (ctx.frame_events()) |*event| {
        if (event.handled) continue;
        switch (event.data) {
            .wheel => |wheel| {
                if (wheel.delta.y == 0) continue;
                if (ctx.match_point(wheel.position, target) != .yes) continue;
                tab.scroll(ctx, wheel.delta.y);
                ctx.handle(event, @src());
                continue;
            },
            .mouse => |mouse| {
                if (mouse.action == .press) {
                    if (ctx.match_point(mouse.position, target) != .yes) continue;
                    // The find bar and the status row take their own presses.
                    const rows = ctx.box_of(tab.rows) orelse continue;
                    const y = mouse.position.y;
                    const inside = y >= rows.y and y < rows.y + rows.height;
                    if (mouse.button == .left and !inside) continue;
                    // Clicking in the terminal body returns keyboard focus from the find bar.
                    if (tab.find.field != .none and ctx.focus == tab.find.field) {
                        ctx.focus = tab.view;
                    }
                } else if (ctx.capture != tab.view or mouse.button != .left) continue;
                if (mouse.button == .right and mouse.action == .press) {
                    tab.menu.open_at(mouse.position);
                    ctx.handle(event, @src());
                    ctx.refresh(@src());
                    // The rest of the frame belongs to the open menu.
                    _ = tab.menu.take_input(ctx);
                    return;
                }
                const hit = hit_at(ctx, tab, mouse.position) orelse continue;
                if (mouse.button == .left) {
                    if (mouse.action == .press) {
                        tab.anchor = hit.byte;
                        tab.caret = hit.byte;
                        if (mouse.clicks >= 2 and hit.line.len != 0) {
                            const end = titan.text_edit.word_right(hit.line, hit.byte - hit.start);
                            tab.anchor = hit.start + titan.text_edit.word_left(hit.line, end);
                            tab.caret = hit.start + end;
                        } else ctx.capture_set(tab.view);
                    } else {
                        tab.caret = hit.byte;
                        ctx.capture_release(tab.view);
                    }
                } else continue;
                ctx.handle(event, @src());
                ctx.refresh(@src());
                continue;
            },
            .motion => |motion| {
                if (ctx.capture != tab.view) continue;
                const hit = hit_at(ctx, tab, motion.position) orelse continue;
                tab.caret = hit.byte;
                ctx.handle(event, @src());
                ctx.refresh(@src());
                continue;
            },
            .focus_lost => ctx.capture_release(tab.view),
            .key => |key| {
                if (key.code == .codepoint and key.codepoint == 'f' and key.mods.is_command()) {
                    ctx.handle(event, @src());
                    if (key.action == .press) {
                        tab.find.shown = true;
                        tab.find.focus = true;
                        ctx.refresh(@src());
                    }
                    continue;
                }
                if (find_focused) continue;
                if (key.mods.super and key.code == .codepoint and key.codepoint == 'c') {
                    try tab.copy(ctx);
                    ctx.handle(event, @src());
                    continue;
                }
            },
            .paste, .compose => if (find_focused) continue,
            else => {},
        }
        // The keys of an ended shell go to its Restart and Close buttons.
        if (!tab.accepts_input()) continue;
        var control: [1]u8 = undefined;
        const bytes = switch (event.data) {
            .key => |key| key_bytes(ctx, key, &control) orelse continue,
            .paste => |paste| ctx.event_text(paste.text),
            .compose => "",
            else => continue,
        };
        ctx.handle(event, @src());
        try tab.send(gpa, bytes);
    }
}

/// `text` as typed into the active tab, each line ended with Enter; past `INPUT_BYTES_MAX`
/// the input is lost, as a typed key would be.
pub fn type_line(tabs: *TerminalTabs, gpa: Allocator, text: []const u8) Allocator.Error!void {
    const tab = tabs.active() orelse return;
    if (!tab.accepts_input()) return;
    if (text.len + 1 > INPUT_BYTES_MAX - tab.input.items.len) {
        tab.input_lost = true;
        return;
    }
    for (text) |byte| try tab.input.append(gpa, if (byte == '\n') '\r' else byte);
    try tab.input.append(gpa, '\r');
}

fn key_bytes(ctx: *titan.Context, key: titan.event.Key, control: *[1]u8) ?[]const u8 {
    // The kill keys of the shell's line editor, from the default emacs bindings of GNU Readline
    // ("Commands For Killing Text", bash(1) READLINE section; zsh's emacs keymap matches):
    // ESC DEL is M-DEL backward-kill-word, ESC d is M-d kill-word, C-u is unix-line-discard
    // (to the line start) and C-k is kill-line (to the line end).
    switch (key.code) {
        .backspace => {
            if (key.mods.super) return "\x15";
            if (key.mods.ctrl) return "\x1b\x7f";
        },
        .delete => {
            if (key.mods.super) return "\x0b";
            if (key.mods.ctrl) return "\x1bd";
        },
        else => {},
    }
    if (key.mods.super) return null;
    if (key.mods.ctrl and key.code == .codepoint) {
        const point = key.codepoint;
        if (point >= 'a' and point <= 'z') {
            control[0] = @intCast(point - 'a' + 1);
            return control;
        }
        return "";
    }
    return switch (key.code) {
        .codepoint => ctx.event_text(key.text),
        .enter => "\r",
        .tab => if (key.mods.shift) "\x1b[Z" else "\t",
        .backspace => "\x7f",
        .escape => "\x1b",
        .insert => "\x1b[2~",
        .delete => "\x1b[3~",
        .home => "\x1b[H",
        .end => "\x1b[F",
        .page_up => "\x1b[5~",
        .page_down => "\x1b[6~",
        .up => "\x1b[A",
        .down => "\x1b[B",
        .right => "\x1b[C",
        .left => "\x1b[D",
        .f1 => "\x1bOP",
        .f2 => "\x1bOQ",
        .f3 => "\x1bOR",
        .f4 => "\x1bOS",
        .f5 => "\x1b[15~",
        .f6 => "\x1b[17~",
        .f7 => "\x1b[18~",
        .f8 => "\x1b[19~",
        .f9 => "\x1b[20~",
        .f10 => "\x1b[21~",
        .f11 => "\x1b[23~",
        .f12 => "\x1b[24~",
    };
}

const Hit = struct { line: []const u8, start: u32, byte: u32 };

fn hit_at(
    ctx: *titan.Context,
    tab: *const Tab,
    point: titan.metrics.Point,
) ?Hit {
    const screen = tab.screen orelse return null;
    const box = ctx.box_of(tab.rows) orelse return null;
    const in_view = grid_count(point.y - box.y, line_pitch(ctx), 0, tab.rows_shown(ctx) - 1);
    const row = tab.first_line(ctx) + in_view;
    var lines = std.mem.splitScalar(u8, screen, '\n');
    var start: u32 = 0;
    for (0..row + 1) |i| {
        const line = lines.next() orelse break;
        if (i == row or lines.index == null) {
            const x = point.x - box.x;
            const col = titan.text_wrap.nearest_edge(ctx.measure.?, .mono, line, x);
            return .{ .line = line, .start = start, .byte = start + col };
        }
        start += @as(u32, @intCast(line.len)) + 1;
    }
    return null;
}

fn line_pitch(ctx: *titan.Context) f32 {
    return @max(1, ctx.text_size(.mono, "M").height);
}

pub fn draw(tabs: *TerminalTabs, ctx: *titan.Context, gpa: Allocator, focused: bool) Error!void {
    const tab = tabs.active() orelse return;
    const view = try titan.column_begin(ctx, @src(), .{
        .tag = "terminal_output",
        .width = .grow,
        .height = .grow,
        .padding = .md,
        .clip_x = true,
        .clip_y = true,
    });
    defer titan.column_end(ctx);
    tab.view = view;
    const inset: f32 = @floatFromInt(ctx.metrics.space(.md));
    const pitch = line_pitch(ctx);
    const advance = @max(1, ctx.text_advance(.mono, "M"));
    const area_box = ctx.box_of(view);
    if (area_box) |box| {
        if (box.width > 0 and box.height > 0) {
            tab.grid = .{
                .columns = grid_count(box.width - 2 * inset, advance, 2, COLUMNS_MAX),
                .rows = grid_count(box.height - 2 * inset - pitch, pitch, 1, ROWS_MAX),
            };
        } else ctx.refresh(@src());
    } else ctx.refresh(@src());
    tab.find.sync(tab.text());
    if (try tab.find.draw_bar(ctx, tab.text(), view)) tab.reveal_match(ctx);
    const first = tab.first_line(ctx);
    if (focused and tab.state == .running and !tab.find.active_focus(ctx)) {
        if (tab.cursor) |cursor| draw_caret(ctx, tab, cursor, first, advance);
    }
    try draw_rows(ctx, tab, first, pitch);
    if (tab.menu.open) {
        const enabled: std.enums.EnumSet(field_menu.Row) = .init(.{
            .copy = tab.selection().len > 0,
            .paste = tab.accepts_input() and ctx.clipboard.available(),
            .select_all = tab.text().len > 0,
        });
        if (try field_menu.draw_menu(&tab.menu, ctx, "terminal_menu", false, enabled)) |row|
            try tab.edit(ctx, gpa, row);
    }
    var status: [48]u8 = undefined;
    const message = switch (tab.state) {
        .opening => "Starting shell…",
        .restored => "Shell closed when the app exited",
        .running => if (tab.input_lost) "Some terminal input was not sent" else return,
        .failed => "Cannot start shell",
        .exited => |code| std.mem.print(&status, "Shell exited ({d})", .{code}) catch unreachable,
        .signaled => |sig| std.mem.print(&status, "Shell stopped ({d})", .{sig}) catch unreachable,
    };
    const bar = try elements.open(ctx).begin_and_close(ctx, div().at(@src())
        .flex_row().w(.grow).items_center().gap(.md));
    defer bar.end(ctx);
    _ = try titan.label(ctx, @src(), message, .{ .role = .mono, .color = .muted, .wrap = .none });
    if (tab.accepts_input()) return;
    if (try titan.Button.draw(ctx, @src(), "Restart shell", .{
        .tag = "terminal_restart",
        .variant = .secondary,
        .size = .compact,
    })) {
        tabs.restart(gpa);
        ctx.focus = view;
        ctx.refresh(@src());
    }
}

fn draw_caret(
    ctx: *titan.Context,
    tab: *const Tab,
    cursor: Cursor,
    first: u32,
    advance: f32,
) void {
    const row = @min(tab.history, tab.last_top(ctx)) + cursor.row;
    if (row < first or row >= first + tab.rows_shown(ctx)) return;
    const outer = ctx.box_of(tab.view) orelse return;
    const box = ctx.box_of(tab.rows) orelse return;
    const pitch = line_pitch(ctx);
    ctx.set_caret(tab.view, .{
        .box = .{
            .x = box.x - outer.x + advance * @as(f32, @floatFromInt(cursor.column)),
            .y = box.y - outer.y + pitch * @as(f32, @floatFromInt(row - first)),
            .width = advance,
            .height = pitch,
        },
        .role = .mono,
    });
}

fn draw_rows(ctx: *titan.Context, tab: *Tab, first: u32, pitch: f32) titan.context.Error!void {
    const rows = try elements.open(ctx).begin_and_close(ctx, div().at(@src())
        .tag("terminal_rows").flex_col().size_full().min_h(0).overflow_hidden());
    defer rows.end(ctx);
    tab.rows = rows.id;
    var lines = std.mem.splitScalar(u8, tab.screen orelse return, '\n');
    const count = if (tab.grid) |grid| grid.rows else ROWS_MAX;
    const marks: timeline_find.Marks = .{
        .body = tab.screen.?,
        .hits = if (tab.find.shown) tab.find.hits[0..tab.find.count] else &.{},
        .current = if (tab.find.shown and tab.find.count > 0) tab.find.current else null,
        .selected = .{ .start = @min(tab.anchor, tab.caret), .end = @max(tab.anchor, tab.caret) },
    };
    for (0..first) |_| _ = lines.next();
    for (0..count) |row| {
        const line = lines.next() orelse break;
        _ = try titan.row_begin(ctx, @src(), .{
            .key = .{ .number = row },
            .height = .{ .fixed = pitch },
        });
        defer titan.row_end(ctx);
        if (line.len != 0) try marks.label(ctx, @src(), line, .{ .role = .mono, .wrap = .none });
    }
}

test {
    _ = @import("terminal_tabs_test.zig");
}

fn grid_count(extent: f32, cell: f32, min: u16, max: u16) u16 {
    return @intFromFloat(@floor(std.math.clamp(
        extent / cell,
        @as(f32, @floatFromInt(min)),
        @as(f32, @floatFromInt(max)),
    )));
}
