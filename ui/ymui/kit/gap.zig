//! Gap: an empty box of a fixed size that keeps two siblings apart.

const std = @import("std");
const context = @import("../context.zig");
const elements = @import("../elements.zig");

const Context = context.Context;
const Error = context.Error;
const Element = elements.Element;
const SourceLocation = std.builtin.SourceLocation;

/// An empty place `width` wide in a row; none for a width of 0 or less.
pub fn w(width: f32) Element {
    if (width <= 0) return .none;
    return elements.div().w(.{ .fixed = width });
}

/// An empty line `height` high across a column; none for a height of 0 or less.
pub fn h(height: f32) Element {
    if (height <= 0) return .none;
    return elements.div().w(.grow).h(.{ .fixed = height });
}

/// `w` in begin/end code, with the id that `src` gives a box there.
pub fn put_w(ctx: *Context, comptime src: SourceLocation, width: f32) Error!void {
    var tree = elements.open(ctx);
    defer tree.close();
    try tree.lower(ctx, w(width).at(src));
}

/// `h` in begin/end code, with the id that `src` gives a box there.
pub fn put_h(ctx: *Context, comptime src: SourceLocation, height: f32) Error!void {
    var tree = elements.open(ctx);
    defer tree.close();
    try tree.lower(ctx, h(height).at(src));
}
