//! Placeholder shapes with a shared decorative clock.

const std = @import("std");
const context = @import("ymui").context;
const element = @import("ymui").element;
const Key = @import("ymui").id.Key;
const shimmer = @import("shimmer.zig");
pub const Tone = enum(u8) { primary, secondary };

pub const LINES_MAX = 16;

/// Dimensions are multiples of the line height. A block can be narrower than one line.
pub const Shape = union(enum) {
    lines: struct { count: u8 = 3, width: f32 = 10 },
    circle: f32,
    block: struct { width: f32, height: f32 },
};

pub const Options = struct {
    key: Key = .none,
    tag: []const u8 = "",
    tone: Tone = .primary,
    animated: bool = true,
};

pub fn skeleton(
    ctx: *context.Context,
    src: std.lang.SourceLocation,
    shape: Shape,
    options: Options,
) context.Error!void {
    const line = ctx.metrics.line;
    var box: shimmer.BoxOptions = .{
        .key = options.key,
        .tag = options.tag,
        .size = undefined,
        .fill = if (options.tone == .primary) .raised else .surface,
        .motion = .{ .enabled = options.animated },
    };
    switch (shape) {
        .circle => |diameter| {
            box.size = .{ .width = diameter * line, .height = diameter * line };
            box.radius = .pill;
            try shimmer.shimmer_box(ctx, src, box);
        },
        .block => |block| {
            box.size = .{ .width = block.width * line, .height = block.height * line };
            try shimmer.shimmer_box(ctx, src, box);
        },
        .lines => |lines| {
            std.debug.assert(std.math.isFinite(lines.width) and lines.width > 0);
            std.debug.assert(lines.count > 0);
            std.debug.assert(lines.count <= LINES_MAX);
            _ = try element.box_begin(ctx, src, .{
                .key = options.key,
                .tag = options.tag,
                .direction = .column,
                .gap = .sm,
            });
            defer ctx.close();
            box.tag = "";
            for (0..lines.count) |index| {
                box.key = .{ .number = index };
                const fraction: f32 = if (index == lines.count - 1 and index != 0) 0.65 else 1;
                box.size = .{
                    .width = @max(1, lines.width * line * fraction),
                    .height = @max(1, line / 2),
                };
                try shimmer.shimmer_box(ctx, src, box);
            }
        },
    }
}
