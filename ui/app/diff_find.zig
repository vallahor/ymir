//! The find bar of the Changes panel: Cmd+F (after a press in the panel) opens a bar over the
//! list's top right. The hits of every file (case-insensitive) are tinted; Enter or Down goes
//! to the next one (opening its file), Shift+Enter or Up to the previous one, Esc closes.
//! The behavior follows src/gui/app_diff_find.odin (find_sync, find_step, find_take, find_bar).
const std = @import("std");
const ymui = @import("ymui");
const patch = @import("diff_patch.zig");
const sel = @import("diff_selection.zig");

const DiffFind = @This();
const Context = ymui.Context;
const Error = ymui.context.Error;

/// The bar's size in logical pixels at a line of 20.
const WIDTH = 320;
const HEIGHT = 34;
/// The hits kept; the count shows a "+" at the limit.
pub const HITS_MAX = 5000;
pub const QUERY_BYTES_MAX = 256;

/// A hit: the row of the store, its file, and the bytes of the drawn (tab-expanded) text.
pub const Hit = struct { file: u32, row: u32, start: u32, end: u32 };

shown: bool = false,
/// The field takes the focus on its next frame.
focus: bool = false,
query: [QUERY_BYTES_MAX]u8 = undefined,
len: u32 = 0,
hits: [HITS_MAX]Hit = undefined,
count: u32 = 0,
current: u32 = 0,
/// The hits match the query and the rows.
synced: bool = false,
/// Scroll to the current hit once.
go: bool = false,
/// The field's id from the last frame: the bar's keys apply while it has the focus.
field: ymui.Id = .none,

/// The hits of one row, for its tint.
pub const Marks = struct {
    hits: []const Hit = &.{},
    current: ?u32 = null,
};

/// Cmd+F opens the bar. The caller calls it only when the last press was in the panel.
pub fn open_keys(find: *DiffFind, ctx: *Context) void {
    for (ctx.frame_events()) |*event| {
        if (event.handled or event.data != .key) continue;
        const key = event.data.key;
        if (key.code != .codepoint or key.codepoint != 'f' or !key.mods.is_command()) continue;
        ctx.handle(event, @src());
        if (key.action != .press) continue;
        find.shown = true;
        find.focus = true;
        ctx.refresh(@src());
    }
}

/// The rows changed: make the hits again.
pub fn invalidate(find: *DiffFind) void {
    find.synced = false;
}

const Source = union(enum) {
    diff: *const patch.Store,
    file: struct { source: []const u8, lines: []const u32 },
};

/// The hits of the query in `src`, made again when the query or the rows change.
fn sync(find: *DiffFind, src: Source) void {
    if (find.synced) return;
    find.synced = true;
    find.count = 0;
    find.current = 0;
    const query = find.query[0..find.len];
    if (query.len == 0) {
        find.go = false;
        return;
    }
    switch (src) {
        .diff => |store| {
            for (0..store.section_count) |file_index| {
                const section = store.section(@intCast(file_index));
                for (section.first..section.first + section.count) |row_index| {
                    const row: u32 = @intCast(row_index);
                    if (store.row(row).kind == .gap) continue;
                    const text = store.text(row);
                    var at: usize = 0;
                    while (find.count < HITS_MAX) {
                        const start = std.ascii.findIgnoreCasePos(text, at, query) orelse break;
                        at = start + query.len;
                        find.hits[find.count] = .{
                            .file = @intCast(file_index),
                            .row = row,
                            .start = @intCast(start),
                            .end = @intCast(at),
                        };
                        find.count += 1;
                    }
                }
            }
        },
        .file => |file| {
            if (file.lines.len < 2) {
                find.go = false;
                return;
            }
            const count = file.lines.len - 1;
            for (0..count) |row_index| {
                const row: u32 = @intCast(row_index);
                const text = sel.line_slice(file.source, file.lines, row);
                var at: usize = 0;
                while (find.count < HITS_MAX) {
                    const start = std.ascii.findIgnoreCasePos(text, at, query) orelse break;
                    at = start + query.len;
                    find.hits[find.count] = .{
                        .file = 0,
                        .row = row,
                        .start = sel.display_byte(text, @intCast(start)),
                        .end = sel.display_byte(text, @intCast(at)),
                    };
                    find.count += 1;
                }
            }
        },
    }
    find.go = find.count > 0;
}

fn step(find: *DiffFind, ctx: *Context, direction: i2) void {
    if (find.count == 0) return;
    const count: i64 = find.count;
    find.current = @intCast(@mod(@as(i64, find.current) + direction, count));
    find.go = true;
    ctx.refresh(@src());
}

/// The hit to scroll to, once: the list opens its file and puts the row a third down.
pub fn take(find: *DiffFind) ?Hit {
    if (!find.shown or !find.go or find.current >= find.count) return null;
    find.go = false;
    return find.hits[find.current];
}

fn before_row(row: u32, hit: Hit) bool {
    return hit.row < row;
}

/// The hits of store row `row`; hits are in row order.
pub fn marks(find: *const DiffFind, row: u32) Marks {
    if (!find.shown or find.count == 0) return .{};
    const hits = find.hits[0..find.count];
    const first = std.sort.partitionPoint(Hit, hits, row, before_row);
    const last = std.sort.partitionPoint(Hit, hits, row + 1, before_row);
    const current = find.current;
    return .{
        .hits = hits[first..last],
        .current = if (current >= first and current < last) @intCast(current - first) else null,
    };
}

/// Esc, Enter, Shift+Enter, Up and Down while the field has the focus.
fn keys(find: *DiffFind, ctx: *Context) i2 {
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

fn close(find: *DiffFind, ctx: *Context) void {
    if (find.field != .none and ctx.focus == find.field) ctx.focus = .none;
    find.shown = false;
    find.field = .none;
    ctx.refresh(@src());
}

/// The bar over the top right of the Changes list box `area`.
pub fn bar(
    find: *DiffFind,
    ctx: *Context,
    store: *const patch.Store,
    area: ymui.metrics.Rect,
) Error!void {
    return find.draw_bar(ctx, .{ .diff = store }, area, "Find in changes");
}

/// The bar over the top right of a File view box `area` (src/gui/app_files.odin:734-740).
pub fn bar_lines(
    find: *DiffFind,
    ctx: *Context,
    source: []const u8,
    lines: []const u32,
    area: ymui.metrics.Rect,
) Error!void {
    return find.draw_bar(
        ctx,
        .{ .file = .{ .source = source, .lines = lines } },
        area,
        "Find in file",
    );
}

fn draw_bar(
    find: *DiffFind,
    ctx: *Context,
    src: Source,
    area: ymui.metrics.Rect,
    placeholder: []const u8,
) Error!void {
    if (!find.shown) return;
    var direction = find.keys(ctx);
    if (!find.shown) return find.close(ctx);
    find.sync(src);
    const pixels = ctx.metrics.unit == .pixel;
    const scale = ctx.metrics.line / 20;
    const width = if (pixels) @min(WIDTH * scale, area.width - 16 * scale) else @min(
        WIDTH / 10,
        area.width - 2,
    );
    const height = if (pixels) HEIGHT * scale else ctx.metrics.line;
    const right = if (pixels) 12 * scale else 1;
    const top = if (pixels) 6 * scale else 0;
    _ = try ymui.Overlay.new()
        .placement(.top_right)
        .origin(.{ .x = area.x + area.width - width - right, .y = area.y + top })
        .occlusion(.block)
        .card(.{
            .tag = "diff_find",
            .direction = .row,
            .align_y = .center,
            .width = .{ .fixed = width },
            .height = .{ .fixed = height },
            .padding = if (pixels) .xs else .none,
            .fill = if (pixels) .surface else .raised,
            .border = if (pixels) .thin else .none,
            .border_color = .border_focus,
            .radius = .card,
            .popup_shadow = pixels,
        })
        .begin(ctx, @src());
    const icon: ymui.command.Icon = .oct_search;
    _ = try ymui.label(ctx, @src(), icon.glyph(), .{ .icon = icon, .color = .faint });
    var buffer: ymui.TextField.TextBuffer = .{ .bytes = &find.query, .len = find.len };
    const edited = try ymui.TextField.new(.none).value(&buffer)
        .tag("diff_find_query")
        .placeholder(placeholder)
        .placeholder_focused(true)
        .embedded(true)
        .height(.grow)
        .focus(if (find.focus) true else null)
        .show(ctx, @src());
    find.focus = false;
    find.field = edited.id;
    find.len = buffer.len;
    if (edited.changed) find.synced = false;
    find.sync(src);
    var bytes: [32]u8 = undefined; // Two u32 counts and their separators.
    const count = std.mem.print(&bytes, "{d}/{d}{s}", .{
        find.current + 1,
        find.count,
        if (find.count >= HITS_MAX) "+" else "",
    }) catch unreachable;
    const label = if (find.len == 0) "" else if (find.count == 0) "No results" else count;
    if (label.len > 0) _ = try ymui.label(ctx, @src(), label, .{
        .tag = "find_count",
        .role = .small,
        .color = if (find.count == 0) .danger else .muted,
        .wrap = .none,
    });
    const Button = struct { icon: ymui.command.Icon, tag: []const u8, tip: []const u8 };
    const buttons = [_]Button{
        .{ .icon = .chevron_up, .tag = "find_up", .tip = "Previous match (⇧↩)" },
        .{ .icon = .chevron_down, .tag = "find_dn", .tip = "Next match (↩)" },
        .{ .icon = .close, .tag = "find_x", .tip = "Close (Esc)" },
    };
    var closed = false;
    for (buttons, 0..) |button, i| {
        const clicked = try ymui.IconButton.button(ctx, @src(), button.icon, .{
            .size = .medium,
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
    ymui.Overlay.end(ctx);
    if (closed) return find.close(ctx);
    if (find.go) ctx.refresh(@src());
    if (direction != 0) find.step(ctx, direction);
}
