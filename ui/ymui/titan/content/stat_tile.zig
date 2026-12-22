//! One number with its name: a muted label, the value, and an optional detail line. Tiles in a
//! row share the width. `StatTile.show(ctx, @src(), "Turns", "128", .{ .detail = "today" })`.

const std = @import("std");
const command = @import("ymui").command;
const context = @import("ymui").context;
const element = @import("ymui").element;
const id_file = @import("ymui").id;
const badges = @import("badges.zig");
const cut_label = @import("cut_label.zig");

const assert = std.debug.assert;
const Context = context.Context;
const Error = context.Error;

pub const Options = struct {
    key: id_file.Key = .none,
    tag: []const u8 = "",
    detail: []const u8 = "",
    /// The color of the value; neutral is the strong text color.
    tone: badges.Tone = .neutral,
    width: element.Sizing = .grow,
};

pub fn show(
    ctx: *Context,
    src: std.lang.SourceLocation,
    label: []const u8,
    value: []const u8,
    options: Options,
) Error!void {
    assert(label.len > 0);
    assert(value.len > 0);
    const color: command.ColorToken = if (options.tone == .neutral)
        .strong
    else
        badges.tone_color(options.tone);
    _ = try element.box_begin(ctx, src, .{
        .key = options.key,
        .tag = options.tag,
        .semantic = .group,
        .accessible_label = label,
        .accessible_value = value,
        .direction = .column,
        .width = options.width,
        .padding = .lg,
        .gap = .xs,
        .fill = .raised,
        .radius = .card,
    });
    defer element.box_end(ctx);
    try cut_label.show(ctx, @src(), label, .{ .role = .small, .color = .muted });
    try cut_label.show(ctx, @src(), value, .{ .role = .h3, .color = color });
    if (options.detail.len > 0) {
        try cut_label.show(ctx, @src(), options.detail, .{ .role = .small, .color = .muted });
    }
}
