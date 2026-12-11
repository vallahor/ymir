//! A section title over a rule, with the reference space above and under it. Its tail includes
//! the rule's thickness. `SectionHeader.new("Appearance").key(i).show(ctx, @src())`.

const std = @import("std");
const component = @import("../component.zig");
const context = @import("../context.zig");
const element = @import("../element.zig");
const id_file = @import("../id.zig");

const SectionHeader = @This();
const Context = context.Context;
const Error = context.Error;
const Key = id_file.Key;
const Source = std.lang.SourceLocation;

options: Options,

const Options = struct {
    title: []const u8,
    key: Key = .none,
    tag: []const u8 = "",
};

pub fn new(title: []const u8) SectionHeader {
    return .{ .options = .{ .title = title } };
}

pub fn key(header: SectionHeader, value: Key) SectionHeader {
    var next = header;
    next.options.key = value;
    return next;
}

pub fn tag(header: SectionHeader, value: []const u8) SectionHeader {
    var next = header;
    next.options.tag = value;
    return next;
}

pub fn show(header: SectionHeader, ctx: *Context, src: Source) Error!void {
    const options = header.options;
    const pixel = ctx.metrics.unit == .pixel;
    const scale = ctx.metrics.line / 20;
    _ = try element.box_begin(ctx, src, .{
        .key = options.key,
        .tag = options.tag,
        .direction = .column,
        .width = .grow,
    });
    defer element.box_end(ctx);
    if (pixel) {
        _ = try element.box_begin(ctx, @src(), .{ .height = .{ .fixed = @round(14 * scale) } });
        element.box_end(ctx);
    }
    _ = try element.box_begin(ctx, @src(), .{
        .width = .grow,
        .height = if (pixel) .{ .fixed = 24 * scale } else .fit,
        .align_y = .center,
    });
    _ = try element.label(ctx, @src(), options.title, .{ .role = .bold, .color = .strong });
    element.box_end(ctx);
    try component.divider(ctx, @src(), .{});
    if (pixel) {
        const line: f32 = @floatFromInt(ctx.metrics.border(.thin));
        _ = try element.box_begin(ctx, @src(), .{
            .height = .{ .fixed = @max(0, @round(4 * scale - line)) },
        });
        element.box_end(ctx);
    }
}
