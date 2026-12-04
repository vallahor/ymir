//! The bounded terminal tab state, with input and screen text at the runtime boundary.
const TerminalTabs = @This();
const std = @import("std");
const ymui = @import("ymui");
const ctx_menu = @import("ctx_menu.zig");
const Error = ymui.context.Error || Allocator.Error;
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
    running,
    exited: u8,
    signaled: u8,
    failed,
};
pub const Tab = struct {
    id: Id,
    grid: ?Grid = null,
    state: State = .opening,
    screen: ?[]const u8 = null,
    cursor: ?Cursor = null,
    input: std.ArrayList(u8) = .empty,
    input_lost: bool = false,
    view: ymui.Id = .none,
    anchor: u32 = 0,
    caret: u32 = 0,
    menu: ctx_menu.CtxMenu = .{},

    pub fn clear_selection(tab: *Tab) void {
        tab.anchor = 0;
        tab.caret = 0;
        tab.menu.close();
    }

    fn copy(tab: *const Tab, ctx: *ymui.Context, gpa: Allocator, act: ctx_menu.Action) Error!void {
        const screen = tab.screen orelse return;
        const bytes = screen[@min(tab.anchor, tab.caret)..@max(tab.anchor, tab.caret)];
        if (bytes.len == 0) return;
        switch (act) {
            .copy_selection => try ctx.copy(bytes),
            .copy_selection_markdown => {
                // Shell output can contain a Markdown fence of its own.
                var fence: usize = 3;
                var ticks: usize = 0;
                for (bytes) |byte| {
                    ticks = if (byte == '`') ticks + 1 else 0;
                    fence = @max(fence, ticks + 1);
                }
                const out = try gpa.alloc(u8, bytes.len + 2 * fence + 2);
                defer gpa.free(out);
                @memset(out[0..fence], '`');
                out[fence] = '\n';
                @memcpy(out[fence + 1 ..][0..bytes.len], bytes);
                out[out.len - fence - 1] = '\n';
                @memset(out[out.len - fence ..], '`');
                try ctx.copy(out);
            },
            else => unreachable,
        }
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

pub fn input(tabs: *TerminalTabs, ctx: *ymui.Context, gpa: Allocator) Error!void {
    const tab = tabs.active() orelse return;
    const target = ctx.target_of(tab.view) orelse return;
    if (tab.menu.open) {
        var items: [ctx_menu.ROWS_MAX]ctx_menu.MenuItem = undefined;
        if (tab.menu.take_input(ctx, tab.menu.selection_rows(.{}, &items), false)) |act|
            try tab.copy(ctx, gpa, act);
        return;
    }
    for (ctx.frame_events()) |*event| {
        if (event.handled) continue;
        switch (event.data) {
            .mouse => |mouse| {
                if (mouse.action == .press) {
                    if (ctx.match_point(mouse.position, target) != .yes) continue;
                } else if (ctx.capture != tab.view or mouse.button != .left) continue;
                const hit = hit_at(ctx, tab, target.box, mouse.position) orelse continue;
                if (mouse.button == .right and mouse.action == .press) {
                    if (tab.anchor == tab.caret or hit.byte < @min(tab.anchor, tab.caret) or
                        hit.byte > @max(tab.anchor, tab.caret)) continue;
                    tab.menu.open_selection(false, mouse.position);
                } else if (mouse.button == .left) {
                    if (mouse.action == .press) {
                        tab.anchor = hit.byte;
                        tab.caret = hit.byte;
                        if (mouse.clicks >= 2 and hit.line.len != 0) {
                            const end = ymui.text_edit.word_right(hit.line, hit.byte - hit.start);
                            tab.anchor = hit.start + ymui.text_edit.word_left(hit.line, end);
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
                const hit = hit_at(ctx, tab, target.box, motion.position) orelse continue;
                tab.caret = hit.byte;
                ctx.handle(event, @src());
                ctx.refresh(@src());
                continue;
            },
            .focus_lost => ctx.capture_release(tab.view),
            .key => |key| if (key.mods.super and key.code == .codepoint and key.codepoint == 'c') {
                try tab.copy(ctx, gpa, .copy_selection);
                ctx.handle(event, @src());
                continue;
            },
            else => {},
        }
        var control: [1]u8 = undefined;
        const bytes = switch (event.data) {
            .key => |key| key_bytes(ctx, key, &control) orelse continue,
            .paste => |paste| ctx.event_text(paste.text),
            .compose => "",
            else => continue,
        };
        ctx.handle(event, @src());
        if (tab.state != .opening and tab.state != .running) continue;
        if (bytes.len > INPUT_BYTES_MAX - tab.input.items.len) {
            tab.input_lost = true;
            continue;
        }
        try tab.input.appendSlice(gpa, bytes);
    }
}

/// `text` as typed into the active tab, each line ended with Enter; past `INPUT_BYTES_MAX`
/// the input is lost, as a typed key would be.
pub fn type_line(tabs: *TerminalTabs, gpa: Allocator, text: []const u8) Allocator.Error!void {
    const tab = tabs.active() orelse return;
    if (tab.state != .opening and tab.state != .running) return;
    if (text.len + 1 > INPUT_BYTES_MAX - tab.input.items.len) {
        tab.input_lost = true;
        return;
    }
    for (text) |byte| try tab.input.append(gpa, if (byte == '\n') '\r' else byte);
    try tab.input.append(gpa, '\r');
}

fn key_bytes(ctx: *ymui.Context, key: ymui.event.Key, control: *[1]u8) ?[]const u8 {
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

fn hit_at(ctx: *ymui.Context, tab: *Tab, box: ymui.metrics.Rect, point: ymui.metrics.Point) ?Hit {
    const screen = tab.screen orelse return null;
    const grid = tab.grid orelse return null;
    const inset: f32 = @floatFromInt(ctx.metrics.space(.md));
    const pitch = @max(1, ctx.text_size(.mono, "M").height);
    const row = grid_count(point.y - box.y - inset, pitch, 0, grid.rows - 1);
    var lines = std.mem.splitScalar(u8, screen, '\n');
    var start: u32 = 0;
    for (0..row + 1) |i| {
        const line = lines.next() orelse break;
        if (i == row or lines.index == null) {
            const x = point.x - box.x - inset;
            const col = ymui.text_wrap.nearest_edge(ctx.measure.?, .mono, line, x);
            return .{ .line = line, .start = start, .byte = start + col };
        }
        start += @as(u32, @intCast(line.len)) + 1;
    }
    return null;
}

pub fn draw(tabs: *TerminalTabs, ctx: *ymui.Context, gpa: Allocator, focused: bool) Error!void {
    const tab = tabs.active() orelse return;
    const view = try ymui.column_begin(ctx, @src(), .{
        .tag = "terminal_output",
        .width = .grow,
        .height = .grow,
        .padding = .md,
        .clip_x = true,
        .clip_y = true,
    });
    defer ymui.column_end(ctx);
    tab.view = view;
    const inset: f32 = @floatFromInt(ctx.metrics.space(.md));
    const cell = ctx.text_size(.mono, "M");
    const pitch = @max(1, cell.height);
    const advance = @max(1, ctx.text_advance(.mono, "M"));
    if (ctx.box_of(view)) |box| {
        tab.grid = .{
            .columns = grid_count(box.width - 2 * inset, advance, 2, COLUMNS_MAX),
            .rows = grid_count(box.height - 2 * inset - pitch, pitch, 1, ROWS_MAX),
        };
    } else ctx.refresh(@src());
    if (focused and tab.state == .running) {
        if (tab.cursor) |cursor| ctx.set_caret(view, .{
            .box = .{
                .x = inset + advance * @as(f32, @floatFromInt(cursor.column)),
                .y = inset + pitch * @as(f32, @floatFromInt(cursor.row)),
                .width = advance,
                .height = pitch,
            },
            .role = .mono,
        });
    }
    try draw_rows(ctx, tab, pitch);
    if (tab.menu.open) {
        var items: [ctx_menu.ROWS_MAX]ctx_menu.MenuItem = undefined;
        if (try tab.menu.draw(ctx, tab.menu.selection_rows(.{}, &items))) |act|
            try tab.copy(ctx, gpa, act);
    }
    var status: [48]u8 = undefined;
    const message = switch (tab.state) {
        .opening => "Starting shell…",
        .running => if (tab.input_lost) "Some terminal input was not sent" else return,
        .failed => "Cannot start shell",
        .exited => |code| std.mem.print(&status, "[process exited {d}]", .{code}) catch unreachable,
        .signaled => |sig| std.mem.print(&status, "[process killed by signal {d}]", .{sig}) catch
            unreachable,
    };
    _ = try ymui.label(ctx, @src(), message, .{ .role = .mono, .color = .muted, .wrap = .none });
}

fn draw_rows(ctx: *ymui.Context, tab: *const Tab, pitch: f32) ymui.context.Error!void {
    var lines = std.mem.splitScalar(u8, tab.screen orelse return, '\n');
    const count = if (tab.grid) |grid| grid.rows else ROWS_MAX;
    var offset: usize = 0;
    for (0..count) |row| {
        const line = lines.next() orelse break;
        _ = try ymui.row_begin(ctx, @src(), .{
            .key = .{ .number = row },
            .height = .{ .fixed = pitch },
        });
        defer ymui.row_end(ctx);
        const lo = @min(line.len, @min(tab.anchor, tab.caret) -| offset);
        const hi = @min(line.len, @max(tab.anchor, tab.caret) -| offset);
        offset += line.len + 1;
        const opts: ymui.element.LabelOptions = .{ .role = .mono, .wrap = .none };
        if (lo == hi) {
            if (line.len != 0) _ = try ymui.label(ctx, @src(), line, opts);
            continue;
        }
        if (lo > 0) _ = try ymui.label(ctx, @src(), line[0..lo], opts);
        {
            _ = try ymui.row_begin(ctx, @src(), .{ .fill = .text_selection });
            defer ymui.row_end(ctx);
            _ = try ymui.label(ctx, @src(), line[lo..hi], opts);
        }
        if (hi < line.len) _ = try ymui.label(ctx, @src(), line[hi..], opts);
    }
}

fn grid_count(extent: f32, cell: f32, min: u16, max: u16) u16 {
    return @intFromFloat(@floor(std.math.clamp(
        extent / cell,
        @as(f32, @floatFromInt(min)),
        @as(f32, @floatFromInt(max)),
    )));
}
