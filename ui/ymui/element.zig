//! The elements that screens call: `box_begin` / `box_end`, `label` and `button`. Each takes
//! `@src()` first and tokens only (spacing, border kind, radius, color token, text role); the
//! frame's Metrics turns the tokens into numbers.

const std = @import("std");
const clay = @import("clay.zig");
const metrics = @import("metrics.zig");
const command = @import("command.zig");
const id_file = @import("id.zig");
const context = @import("context.zig");

const Context = context.Context;
const Error = context.Error;
const Id = id_file.Id;
const Key = id_file.Key;
const ColorToken = command.ColorToken;
const SourceLocation = std.lang.SourceLocation;

pub const Direction = enum(u8) { row, column };
pub const Align = enum(u8) { start, center, end };

pub const Sizing = union(enum) {
    /// The size of the content.
    fit,
    /// The space that is left, shared with the other `grow` siblings.
    grow,
    /// A part (0 to 1) of the parent.
    percent: f32,
};

pub const BoxOptions = struct {
    key: Key = .none,
    direction: Direction = .row,
    width: Sizing = .fit,
    height: Sizing = .fit,
    padding: metrics.Space = .none,
    gap: metrics.Space = .none,
    fill: ColorToken = .none,
    border: metrics.BorderKind = .none,
    border_color: ColorToken = .border,
    radius: metrics.Radius = .none,
    align_x: Align = .start,
    align_y: Align = .start,
    clip_x: bool = false,
    clip_y: bool = false,
};

pub const Wrap = enum(u8) { words, newlines, none };

pub const LabelOptions = struct {
    key: Key = .none,
    role: metrics.TextRole = .ui,
    color: ColorToken = .text,
    mods: metrics.Modifiers = .{},
    wrap: Wrap = .words,
};

fn sizing_axis(sizing: Sizing) clay.SizingAxis {
    return switch (sizing) {
        .fit => .{ .type = .fit },
        .grow => .{ .type = .grow },
        .percent => |part| .{ .size = .{ .percent = part }, .type = .percent },
    };
}

/// The padding of a box. A bordered box keeps at least the border's width inside on each
/// side: Clay draws a border over the box, and in cells it would cover the content.
pub fn box_padding(frame_metrics: *const Metrics, padding: metrics.Space, border: metrics.BorderKind) u16 {
    return @max(frame_metrics.space(padding), frame_metrics.border(border));
}

const Metrics = metrics.Metrics;

/// The Clay declaration of a box in the frame's unit.
pub fn box_declaration(ctx: *const Context, options: BoxOptions) clay.ElementDeclaration {
    const frame_metrics = &ctx.metrics;
    const padding = box_padding(frame_metrics, options.padding, options.border);
    const border_width = frame_metrics.border(options.border);
    const radius = frame_metrics.radius(options.radius);
    return .{
        .layout = .{
            .sizing = .{ .width = sizing_axis(options.width), .height = sizing_axis(options.height) },
            .padding = .{ .left = padding, .right = padding, .top = padding, .bottom = padding },
            .child_gap = frame_metrics.space(options.gap),
            .child_alignment = .{
                .x = switch (options.align_x) {
                    .start => .left,
                    .center => .center,
                    .end => .right,
                },
                .y = switch (options.align_y) {
                    .start => .top,
                    .center => .center,
                    .end => .bottom,
                },
            },
            .layout_direction = switch (options.direction) {
                .row => .left_to_right,
                .column => .top_to_bottom,
            },
        },
        .background_color = if (options.fill == .none) .{} else ctx.rgba_of(options.fill),
        .corner_radius = .{
            .top_left = radius,
            .top_right = radius,
            .bottom_left = radius,
            .bottom_right = radius,
        },
        .clip = .{ .horizontal = options.clip_x, .vertical = options.clip_y },
        .border = .{
            .color = if (options.border == .none) .{} else ctx.rgba_of(options.border_color),
            .width = .{
                .left = border_width,
                .right = border_width,
                .top = border_width,
                .bottom = border_width,
            },
        },
    };
}

/// Opens a box; the elements until `box_end` are in it and in its id scope.
pub fn box_begin(ctx: *Context, src: SourceLocation, options: BoxOptions) Error!Id {
    const id = try ctx.make_id(src, options.key);
    try ctx.open(id, box_declaration(ctx, options), .{
        .color = options.fill,
        .border_color = options.border_color,
        .border = options.border,
        .radius = options.radius,
    });
    return id;
}

pub fn box_end(ctx: *Context) void {
    ctx.close();
}

/// A text in the open box.
pub fn label(ctx: *Context, src: SourceLocation, text: []const u8, options: LabelOptions) Error!Id {
    const id = try ctx.make_id(src, options.key);
    try ctx.text_element(id, text, .{
        .text_color = ctx.rgba_of(options.color),
        .wrap_mode = switch (options.wrap) {
            .words => .words,
            .newlines => .newlines,
            .none => .none,
        },
    }, .{ .role = options.role, .mods = options.mods, .color = options.color });
    return id;
}

pub const ButtonOptions = struct {
    key: Key = .none,
    role: metrics.TextRole = .ui,
};

/// A bordered box with a label. True when a left press and its release both fall on it: in
/// one frame or in two (the press takes the focus and the capture).
pub fn button(ctx: *Context, src: SourceLocation, text: []const u8, options: ButtonOptions) Error!bool {
    const id = try ctx.make_id(src, options.key);
    const focused = ctx.focus == id;
    try ctx.open(id, box_declaration(ctx, .{
        .padding = .xs,
        .border = if (focused) .focus else .thin,
        .border_color = if (focused) .focus else .border,
        .fill = .raised,
        .radius = .round,
    }), .{
        .color = .raised,
        .border_color = if (focused) .focus else .border,
        .border = if (focused) .focus else .thin,
        .radius = .round,
    });
    _ = try label(ctx, src, text, .{ .role = options.role });
    ctx.close();
    const box = ctx.box_of(id) orelse return false;
    return clicked(ctx, src, .{ .id = id, .box = box });
}

/// Takes the left presses and releases of `target` in time order; true when a release ends a
/// press of the target inside its box.
pub fn clicked(ctx: *Context, src: SourceLocation, target: context.Target) bool {
    var result = false;
    for (ctx.frame_events()) |*event| {
        const mouse = switch (event.data) {
            .mouse => |mouse| mouse,
            else => continue,
        };
        if (mouse.button != .left) continue;
        if (ctx.match(event, target) != .yes) continue;
        ctx.handle(event, src);
        switch (mouse.action) {
            .press => {
                ctx.capture = target.id;
                ctx.focus = target.id;
            },
            .release => {
                if (ctx.capture == target.id) {
                    ctx.capture = .none;
                    if (target.box.contains(mouse.position)) result = true;
                }
            },
        }
    }
    return result;
}
