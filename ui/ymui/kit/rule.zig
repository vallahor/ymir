//! Rule: a line in the border color, across a column (`h`) or down a row (`v`), as thick as
//! the caller gives. `hairline` is the thickness of a one-pixel line: none in cells.

const std = @import("std");
const context = @import("../context.zig");
const elements = @import("../elements.zig");

const Context = context.Context;
const Error = context.Error;
const Element = elements.Element;
const SourceLocation = std.builtin.SourceLocation;

/// A line `thickness` high across its column.
pub fn h(thickness: f32) Element {
    return elements.div().w(.grow).h(.{ .fixed = thickness }).bg(.border);
}

/// A line `thickness` wide down its row.
pub fn v(thickness: f32) Element {
    return elements.div().w(.{ .fixed = thickness }).h(.grow).bg(.border);
}

/// 1 in pixels, 0 in cells: a terminal has no line thinner than a cell.
pub fn hairline(ctx: *const Context) f32 {
    return if (ctx.metrics.unit == .pixel) 1 else 0;
}

/// `h` in begin/end code, with the id that `src` gives a box there.
pub fn put_h(ctx: *Context, comptime src: SourceLocation, thickness: f32) Error!void {
    var tree = elements.open(ctx);
    defer tree.close();
    try tree.lower(ctx, h(thickness).at(src));
}

/// `v` in begin/end code, with the id that `src` gives a box there.
pub fn put_v(ctx: *Context, comptime src: SourceLocation, thickness: f32) Error!void {
    var tree = elements.open(ctx);
    defer tree.close();
    try tree.lower(ctx, v(thickness).at(src));
}
