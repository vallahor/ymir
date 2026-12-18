//! Labels, help and validation messages for a single form control:
//!
//! `const opened = try Field.new(key).label("Name").required(true).begin(ctx, @src());`, then
//! the control with `opened.invalid` in its states, then `Field.end(ctx)`.

const Field = @This();

const std = @import("std");
const command = @import("ymui").command;
const context = @import("ymui").context;
const element = @import("ymui").element;
const id_file = @import("ymui").id;
const Span = @import("ymui").event.Span;

const Context = context.Context;
const Error = context.Error;
const Id = id_file.Id;
const Key = id_file.Key;
const SourceLocation = std.lang.SourceLocation;
const log = std.log.scoped(.ymui_field);

key: Key = .none,
look: Look = .{},

const Look = struct {
    label: []const u8 = "",
    description: []const u8 = "",
    error_text: []const u8 = "",
    required: bool = false,
    /// Mutes the label. Also pass this flag to the control to disable its events.
    disabled: bool = false,
    tag: []const u8 = "",
};

/// The open field: pass `invalid` to the style states of its control.
pub const Opened = struct { id: Id, invalid: bool };

pub fn new(key: Key) Field {
    return .{ .key = key };
}

pub fn label(field: Field, text: []const u8) Field {
    var next = field;
    next.look.label = text;
    return next;
}

/// A muted note below the control.
pub fn description(field: Field, text: []const u8) Field {
    var next = field;
    next.look.description = text;
    return next;
}

/// A danger note below the control; a nonempty text makes the field invalid.
pub fn error_text(field: Field, text: []const u8) Field {
    var next = field;
    next.look.error_text = text;
    return next;
}

/// A danger star after the label.
pub fn required(field: Field, flag: bool) Field {
    var next = field;
    next.look.required = flag;
    return next;
}

pub fn disabled(field: Field, flag: bool) Field {
    var next = field;
    next.look.disabled = flag;
    return next;
}

pub fn tag(field: Field, name: []const u8) Field {
    var next = field;
    next.look.tag = name;
    return next;
}

const Content = struct {
    label: Span,
    description: Span,
    error_text: Span,
    control_start: u32,
};

/// Opens a field for one control. Pass `invalid` to its style states and call `end`.
pub fn begin(field: Field, ctx: *Context, src: SourceLocation) Error!Opened {
    const options = field.look;
    const id = try element.box_begin(ctx, src, .{
        .tag = options.tag,
        .key = field.key,
        .direction = .column,
        .width = .grow,
        .gap = .xs,
        .semantic = .group,
        .states = .{ .disabled = options.disabled },
    });
    errdefer ctx.close();
    var content: Content = .{
        .label = try ctx.add_text(options.label),
        .description = try ctx.add_text(options.description),
        .error_text = try ctx.add_text(options.error_text),
        .control_start = 0,
    };
    try field_label(ctx, options);
    std.debug.assert(ctx.data.items.len <= ctx.options.elements_max);
    content.control_start = @intCast(ctx.data.items.len);
    const saved = try ctx.state(?Content, id, 0, null);
    saved.* = content;
    return .{ .id = id, .invalid = content.error_text.len > 0 };
}

pub fn end(ctx: *Context) void {
    std.debug.assert(ctx.scope.items.len > 0);
    const id = ctx.scope.items[ctx.scope.items.len - 1];
    // The matching begin reserved this slot in the same frame.
    const saved = ctx.state(?Content, id, 0, null) catch unreachable;
    const content = saved.*.?;
    saved.* = null;
    defer ctx.close();
    field_name_control(ctx, content);
    field_notes(ctx, content) catch |err| {
        log.warn("Cannot draw field help: {t}", .{err});
    };
}

fn field_label(ctx: *Context, options: Look) Error!void {
    _ = try element.box_begin(ctx, @src(), .{ .width = .grow, .align_y = .center });
    defer ctx.close();
    _ = try element.label(ctx, @src(), options.label, .{
        .color = if (options.disabled) .muted else .text,
    });
    if (options.required) {
        _ = try element.label(ctx, @src(), " *", .{ .color = .danger, .wrap = .none });
    }
}

fn field_name_control(ctx: *Context, content: Content) void {
    std.debug.assert(content.control_start <= ctx.data.items.len);
    std.debug.assert(ctx.data.items.len <= ctx.options.elements_max);
    // Visual wrappers have no control semantic. Name the first actual control, not its text.
    for (ctx.data.items[content.control_start..]) |*data| {
        switch (data.semantic) {
            .text_field, .button, .toggle, .checkbox, .radio, .segmented, .slider => {
                data.label = content.label;
                return;
            },
            else => {},
        }
    }
}

fn field_notes(ctx: *Context, content: Content) Error!void {
    if (content.description.len > 0) {
        _ = try element.label(ctx, @src(), ctx.event_text(content.description), .{
            .role = .small,
            .color = .muted,
        });
    }
    if (content.error_text.len == 0) return;
    _ = try element.box_begin(ctx, @src(), .{ .width = .grow, .gap = .xs });
    defer ctx.close();
    const id = try ctx.make_id(@src(), .none);
    {
        // Keep the icon with the first line if the error wraps.
        const line = ctx.label_size(.{ .role = .small }, " ").height;
        _ = try element.box_begin(ctx, @src(), .{
            .height = .{ .fixed = line },
            .align_y = .center,
        });
        defer ctx.close();
        const icon: command.Icon = .circle_alert;
        _ = try element.label(ctx, @src(), icon.glyph(), .{
            .role = .small,
            .color = .danger,
            .icon = icon,
            .icon_size = .small,
            .ink_anchor = if (ctx.options.form_ink_alignment)
                .{ .adjacent_text = .{ .id = id, .line_height = line } }
            else
                .none,
            .wrap = .none,
        });
    }
    try ctx.text_element(id, ctx.event_text(content.error_text), .{
        .text_color = ctx.rgba_of(.danger),
        .wrap_mode = .words,
    }, .{
        .semantic = .status,
        .role = .small,
        .color = .danger,
        .text_width = .advance,
    });
}

test {
    _ = @import("field_test.zig");
}
