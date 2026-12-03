//! FoldSummary: what a folded group hides, in its header: a dot in the color of its most
//! urgent row and the count of its rows. It adds its marks to the open row as siblings.

const std = @import("std");
const command = @import("../command.zig");
const context = @import("../context.zig");
const element = @import("../element.zig");
const elements = @import("../elements.zig");
const id_file = @import("../id.zig");

const Context = context.Context;
const Error = context.Error;
const Element = elements.Element;
const Window = elements.Window;
const SourceLocation = std.builtin.SourceLocation;

const Slot = struct {
    dot: command.ColorToken,
    count: u32,
};

/// A dot in `dot` (none for `.none`) and `count` (none for 0).
pub fn new(dot: command.ColorToken, count: u32) Element {
    const window = elements.active_window();
    const index = window.alloc_slot(Slot, .{ .dot = dot, .count = count }) orelse return .none;
    return elements.widget(.{ .lower = lower, .data = index });
}

/// `new` in begin/end code.
pub fn put(
    ctx: *Context,
    comptime src: SourceLocation,
    dot: command.ColorToken,
    count: u32,
) Error!void {
    var tree = elements.open(ctx);
    defer tree.close();
    try tree.lower(ctx, new(dot, count).at(src));
}

fn lower(ctx: *Context, window: *Window, id: id_file.Id, node: Element) Error!void {
    _ = id;
    const slot = window.get_slot(Slot, window.widget_of(node).data);
    if (slot.dot != .none) {
        _ = try element.label(ctx, @src(), command.Icon.circle_dot.glyph(), .{
            .icon = .circle_dot,
            .role = .small,
            .color = slot.dot,
            .wrap = .none,
        });
    }
    if (slot.count > 0) {
        var count_buffer: [16]u8 = undefined;
        const count = std.mem.print(&count_buffer, "{d}", .{slot.count}) catch unreachable;
        _ = try element.label(ctx, @src(), count, .{
            .role = .small,
            .color = .faint,
            .wrap = .none,
        });
    }
}
