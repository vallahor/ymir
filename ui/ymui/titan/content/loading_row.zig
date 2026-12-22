//! The one line that a list or a pane shows while it loads: a spinner and what loads.
//! `LoadingRow.show(ctx, @src(), "Loading branches…", .{})`.

const std = @import("std");
const command = @import("ymui").command;
const context = @import("ymui").context;
const element = @import("ymui").element;
const id_file = @import("ymui").id;
const spinner = @import("spinner.zig");

const assert = std.debug.assert;
const Context = context.Context;
const Error = context.Error;

pub const Options = struct {
    key: id_file.Key = .none,
    tag: []const u8 = "",
};

pub fn show(
    ctx: *Context,
    src: std.lang.SourceLocation,
    text: []const u8,
    options: Options,
) Error!void {
    assert(text.len > 0);
    _ = try element.box_begin(ctx, src, .{
        .key = options.key,
        .tag = options.tag,
        .semantic = .status,
        .accessible_label = text,
        .width = .grow,
        .padding = .md,
        .gap = .md,
        .align_y = .center,
    });
    defer element.box_end(ctx);
    try spinner.draw(ctx, @src(), .{ .size = .compact, .accessible_label = text });
    _ = try element.label(ctx, @src(), text, .{ .color = .muted });
}
