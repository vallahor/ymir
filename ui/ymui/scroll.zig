//! A scroll list with a virtual window: the caller gives the count of rows, and draws only the
//! rows of the window that the list answers. Every row has the same height (one text line by
//! default), so the window comes from the offset alone. The offset is in rows and lives in the
//! retained store; the wheel over the list moves it, and `reveal` keeps a row in view (a
//! selection that moves with the keys).

const std = @import("std");
const metrics = @import("metrics.zig");
const id_file = @import("id.zig");
const context = @import("context.zig");
const element = @import("element.zig");

const Context = context.Context;
const Error = context.Error;
const Id = id_file.Id;
const Key = id_file.Key;
const SourceLocation = std.lang.SourceLocation;

const assert = std.debug.assert;

pub const ScrollListOptions = struct {
    key: Key = .none,
    tag: []const u8 = "",
    /// The rows in view: the height of the list.
    rows: u16,
    /// The height of a row in the frame's unit; null: one line of the metrics.
    row_height: ?f32 = null,
    width: element.Sizing = .grow,
    gap: metrics.Space = .none,
    /// Scroll so that this row is in view.
    reveal: ?u32 = null,
};

/// The rows to draw: `first` up to `end` (not included).
pub const Window = struct {
    id: Id,
    first: u32,
    end: u32,
};

/// The offset of a list with `count` rows and `rows` in view, from `offset` moved by `delta`
/// rows and kept so that `reveal` is in view.
pub fn clamp_offset(offset: i64, count: u32, rows: u16, reveal: ?u32) u32 {
    const last: i64 = @max(0, @as(i64, count) - rows);
    var result = std.math.clamp(offset, 0, last);
    if (reveal) |row| {
        assert(row < count);
        if (row < result) result = row;
        if (row >= result + rows) result = @as(i64, row) + 1 - rows;
    }
    return @intCast(result);
}

/// Opens the list; draw the rows of the window, then call `scroll_list_end`.
pub fn scroll_list_begin(ctx: *Context, src: SourceLocation, count: u32, options: ScrollListOptions) Error!Window {
    assert(options.rows > 0);
    const id = try ctx.make_id(src, options.key);
    const offset = try ctx.state(u32, id, 0, 0);
    var moved: i64 = offset.*;
    if (ctx.target_of(id)) |target| {
        for (ctx.frame_events()) |*event| {
            const wheel = switch (event.data) {
                .wheel => |wheel| wheel,
                else => continue,
            };
            if (ctx.match(event, target) != .yes) continue;
            ctx.handle(event, src);
            moved += @intFromFloat(wheel.delta.y);
        }
    }
    offset.* = clamp_offset(moved, count, options.rows, options.reveal);
    const row_height = options.row_height orelse ctx.metrics.line;
    const rows: f32 = @floatFromInt(options.rows);
    const gap: f32 = @floatFromInt(ctx.metrics.space(options.gap));
    try element.box_open(ctx, id, .{
        .tag = options.tag,
        .direction = .column,
        .width = options.width,
        .height = .{ .fixed = rows * row_height + (rows - 1) * gap },
        .gap = options.gap,
        .clip_x = true,
        .clip_y = true,
    });
    return .{ .id = id, .first = offset.*, .end = @min(count, offset.* + options.rows) };
}

pub fn scroll_list_end(ctx: *Context) void {
    ctx.close();
}

test "ymui scroll: the offset stays in range and follows the revealed row" {
    try std.testing.expectEqual(0, clamp_offset(-3, 10, 4, null));
    try std.testing.expectEqual(6, clamp_offset(9, 10, 4, null));
    try std.testing.expectEqual(0, clamp_offset(2, 3, 4, null));
    try std.testing.expectEqual(5, clamp_offset(0, 10, 4, 8));
    try std.testing.expectEqual(1, clamp_offset(6, 10, 4, 1));
    try std.testing.expectEqual(3, clamp_offset(3, 10, 4, 5));
}
