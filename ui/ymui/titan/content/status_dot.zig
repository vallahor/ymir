//! A small dot in the color of a state. Color is never the only carrier of a state (D6), so the
//! dot takes the name of the state. It shows as text beside the dot, or in a tooltip:
//! `StatusDot.show(ctx, @src(), .success, "Running", .{ .text = true })`.

const std = @import("std");
const command = @import("ymui").command;
const context = @import("ymui").context;
const element = @import("ymui").element;
const id_file = @import("ymui").id;
const badges = @import("badges.zig");
const tooltip = @import("../overlays/tooltip.zig");

const assert = std.debug.assert;
const Context = context.Context;
const Error = context.Error;

/// The side of the dot in logical pixels.
const SIDE = 8;
const GLYPH = "●";

pub const Options = struct {
    key: id_file.Key = .none,
    tag: []const u8 = "",
    /// Draw the name after the dot. False: the name shows in a tooltip.
    text: bool = false,
};

pub fn show(
    ctx: *Context,
    src: std.lang.SourceLocation,
    tone: badges.Tone,
    name: []const u8,
    options: Options,
) Error!void {
    assert(name.len > 0);
    const id = try ctx.make_id(src, options.key);
    try element.box_open(ctx, id, .{
        .tag = options.tag,
        .semantic = .status,
        .accessible_label = name,
        .gap = .sm,
        .align_y = .center,
    });
    defer element.box_end(ctx);
    const color: command.ColorToken = badges.tone_color(tone);
    if (ctx.metrics.unit == .cell) {
        _ = try element.label(ctx, @src(), GLYPH, .{ .color = color, .wrap = .none });
    } else {
        const side = ctx.metrics.px(SIDE, 1);
        _ = try element.box_begin(ctx, @src(), .{
            .width = .{ .fixed = side },
            .height = .{ .fixed = side },
            .fill = color,
            .radius = .pill,
        });
        element.box_end(ctx);
    }
    if (options.text) {
        _ = try element.label(ctx, @src(), name, .{
            .role = .small,
            .color = .muted,
            .wrap = .none,
        });
    } else try tooltip.Tooltip.new(id).text(name).show(ctx);
}
