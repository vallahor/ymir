//! A change count: `+N` in the add color and `-M` in the remove color, in few letters (1.2k);
//! a zero total does not show. `DiffStat.new(add, del, gap)` is the element, `draw` the same
//! labels for a begin/end screen.

const std = @import("std");
const context = @import("../context.zig");
const element = @import("../element.zig");
const elements = @import("../elements.zig");
const id_file = @import("../id.zig");

const assert = std.debug.assert;
const Context = context.Context;
const Error = context.Error;
const Element = elements.Element;
const Id = id_file.Id;
const Window = elements.Window;

/// The bytes of a compact count with its sign (`+12.3k`).
pub const COUNT_BYTES_MAX = 24;

const Slot = struct { add: u64, del: u64, gap: f32 };

/// The two counts with `gap` (in the frame's unit) between them.
pub fn new(add: u64, del: u64, gap: f32) Element {
    assert(gap >= 0);
    const window = elements.active_window();
    const index = window.alloc_slot(Slot, .{ .add = add, .del = del, .gap = gap }) orelse
        return .none;
    return elements.widget(.{ .lower = lower, .data = index });
}

fn lower(ctx: *Context, window: *Window, id: Id, node: Element) Error!void {
    _ = id;
    const slot = window.get_slot(Slot, window.widget_of(node).data);
    try draw(ctx, slot.add, slot.del, slot.gap);
}

/// The counts as labels in the open element.
pub fn draw(ctx: *Context, add: u64, del: u64, gap: f32) Error!void {
    var add_buffer: [COUNT_BYTES_MAX]u8 = undefined;
    var del_buffer: [COUNT_BYTES_MAX]u8 = undefined;
    if (add > 0) {
        _ = try element.label(ctx, @src(), signed(&add_buffer, '+', add), .{
            .role = .mono,
            .type_style = .stat,
            .color = .success,
            .wrap = .none,
        });
    }
    if (del > 0) {
        if (add > 0 and gap > 0) {
            _ = try element.box_begin(ctx, @src(), .{ .width = .{ .fixed = gap } });
            element.box_end(ctx);
        }
        _ = try element.label(ctx, @src(), signed(&del_buffer, '-', del), .{
            .role = .mono,
            .type_style = .stat,
            .color = .danger,
            .wrap = .none,
        });
    }
}

/// `sign` and the compact count of `n`.
pub fn signed(buffer: *[COUNT_BYTES_MAX]u8, sign: u8, n: u64) []const u8 {
    buffer[0] = sign;
    const rest = compact_count(buffer[1..], n);
    return buffer[0 .. 1 + rest.len];
}

/// A count in few letters: 999, 1.2k, 12k, 3.4m, 5b. Under 10 of a unit it keeps one decimal
/// (without a `.0`); from 10 it rounds to a whole number.
pub fn compact_count(buffer: []u8, n: u64) []const u8 {
    assert(buffer.len >= COUNT_BYTES_MAX - 1);
    if (n < 1000) return std.mem.print(buffer, "{d}", .{n}) catch unreachable;
    const units = [_]u8{ 'k', 'm', 'b' };
    var value: f64 = @floatFromInt(n);
    for (units) |unit| {
        value /= 1000;
        if (value < 1000 or unit == 'b') {
            if (value < 10) {
                const tenths: u64 = @intFromFloat(@round(value * 10));
                const whole = tenths / 10;
                const part = tenths % 10;
                if (part == 0) return std.mem.print(buffer, "{d}{c}", .{ whole, unit }) catch
                    unreachable;
                const args = .{ whole, part, unit };
                return std.mem.print(buffer, "{d}.{d}{c}", args) catch unreachable;
            }
            const whole: u64 = @intFromFloat(value + 0.5);
            return std.mem.print(buffer, "{d}{c}", .{ whole, unit }) catch unreachable;
        }
    }
    unreachable;
}
