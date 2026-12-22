//! A section title over a rule, with the reference space above and under it. Its tail includes
//! the rule's thickness. `SectionHeader.new("Appearance").key(i).show(ctx, @src())`.
//! `begin` and `end` in place of `show` leave the end of the title row open for controls.
//! `.compact(true)` is the heading of a group in a list, a menu or a sidebar: one small quiet
//! line with no rule.

const std = @import("std");
const cut_label = @import("../content/cut_label.zig");
const component = @import("ymui").component;
const context = @import("ymui").context;
const element = @import("ymui").element;
const id_file = @import("ymui").id;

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
    compact: bool = false,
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

pub fn compact(header: SectionHeader, value: bool) SectionHeader {
    var next = header;
    next.options.compact = value;
    return next;
}

pub fn show(header: SectionHeader, ctx: *Context, src: Source) Error!void {
    try header.begin(ctx, src);
    try header.end(ctx);
}

/// Opens the title row after its title. Draw the controls of the section, then call `end`.
pub fn begin(header: SectionHeader, ctx: *Context, src: Source) Error!void {
    const options = header.options;
    if (options.compact) {
        _ = try element.box_begin(ctx, src, .{
            .key = options.key,
            .tag = options.tag,
            .width = .grow,
            .height = .{ .fixed = ctx.metrics.control_height(.default) },
            .align_y = .center,
            .padding_x = .md,
            .gap = .sm,
        });
        return cut_label.show(ctx, @src(), options.title, .{ .role = .small, .color = .muted });
    }
    const pixel = ctx.metrics.unit == .pixel;
    const scale = ctx.metrics.line / 20;
    _ = try element.box_begin(ctx, src, .{
        .key = options.key,
        .tag = options.tag,
        .direction = .column,
        .width = .grow,
    });
    if (pixel) {
        _ = try element.box_begin(ctx, @src(), .{ .height = .{ .fixed = @round(14 * scale) } });
        element.box_end(ctx);
    }
    _ = try element.box_begin(ctx, @src(), .{
        .width = .grow,
        .height = if (pixel) .{ .fixed = 24 * scale } else .fit,
        .align_y = .center,
        .gap = .sm,
    });
    try cut_label.show(ctx, @src(), options.title, .{ .role = .bold, .color = .strong });
}

/// Closes the title row and draws the rule.
pub fn end(header: SectionHeader, ctx: *Context) Error!void {
    element.box_end(ctx);
    if (header.options.compact) return;
    defer element.box_end(ctx);
    const pixel = ctx.metrics.unit == .pixel;
    const scale = ctx.metrics.line / 20;
    try component.divider(ctx, @src(), .{});
    if (pixel) {
        const line: f32 = @floatFromInt(ctx.metrics.border(.thin));
        _ = try element.box_begin(ctx, @src(), .{
            .height = .{ .fixed = @max(0, @round(4 * scale - line)) },
        });
        element.box_end(ctx);
    }
}
