//! A layout and submit scope for fields. Keep this value for one frame only.

const Form = @This();
const std = @import("std");
const buttons = @import("buttons.zig");
const context = @import("context.zig");
const element = @import("element.zig");
const field = @import("field.zig");
const ids = @import("id.zig");
const Span = @import("event.zig").Span;

const Context = context.Context;
const Error = context.Error;
const SourceLocation = std.lang.SourceLocation;

id: ids.Id,
label_width: ?f32,
disabled: bool,
tab_index: u16,
active: ?Active = null,
first_invalid: ids.Id = .none,
enter: bool = false,

const Active = struct {
    label: Span,
    control_start: u32,
    invalid: bool,
    disabled: bool,
};

pub const Options = struct {
    key: ids.Key = .none,
    tag: []const u8 = "",
    disabled: bool = false,
    tab_index: u16 = 0,
    width: element.Sizing = .grow,
    /// Null stacks the label and notes with their control. Otherwise the label and notes
    /// occupy a leading column with this fixed width in the frame's unit.
    label_width: ?f32 = null,
};

pub const Field = struct { invalid: bool, disabled: bool };

pub const Control = struct {
    id: ids.Id,
    /// Forward the submit result from controls that consume Enter, such as text_input.
    submitted: bool = false,
};

pub const Submit = struct {
    label: []const u8 = "Submit",
    tag: []const u8 = "",
    disabled: bool = false,
};

pub fn form_begin(ctx: *Context, src: SourceLocation, options: Options) Error!Form {
    if (options.label_width) |width| {
        std.debug.assert(std.math.isFinite(width) and width > 0);
    }
    const id = try element.box_begin(ctx, src, .{
        .key = options.key,
        .tag = options.tag,
        .semantic = .group,
        .direction = .column,
        .width = options.width,
        .gap = .md,
    });
    return .{
        .id = id,
        .label_width = options.label_width,
        .disabled = options.disabled,
        .tab_index = options.tab_index,
    };
}

/// Open a row for one control. Pass the returned flags to its options.
pub fn field_begin(
    form: *Form,
    ctx: *Context,
    src: SourceLocation,
    options: field.FieldOptions,
) Error!Field {
    std.debug.assert(form.active == null);
    var item = options;
    item.disabled = options.disabled or form.disabled;
    const label = try ctx.add_text(item.label);
    const invalid = if (form.label_width) |width|
        try horizontal(ctx, src, item, width)
    else
        (try field.field_begin(ctx, src, item)).invalid;
    std.debug.assert(ctx.data.items.len <= ctx.options.elements_max);
    form.active = .{
        .control_start = @intCast(ctx.data.items.len),
        .label = label,
        .invalid = invalid,
        .disabled = item.disabled,
    };
    return .{ .invalid = invalid, .disabled = item.disabled };
}

fn horizontal(
    ctx: *Context,
    src: SourceLocation,
    item: field.FieldOptions,
    label_width: f32,
) Error!bool {
    _ = try element.box_begin(ctx, src, .{
        .key = item.key,
        .tag = item.tag,
        .width = .grow,
        .gap = .md,
        .semantic = .group,
    });
    errdefer ctx.close();
    _ = try element.box_begin(ctx, @src(), .{ .width = .{ .fixed = label_width } });
    defer ctx.close();
    var label = item;
    label.key = .none;
    label.tag = "";
    const opened = try field.field_begin(ctx, @src(), label);
    field.field_end(ctx);
    return opened.invalid;
}

/// Associate the label with the actual control and keep the first enabled invalid ID.
pub fn field_end(form: *Form, ctx: *Context, src: SourceLocation, control: Control) void {
    std.debug.assert(control.id != .none);
    const active = form.active.?;
    form.active = null;
    if (form.label_width == null) field.field_end(ctx) else ctx.close();
    std.debug.assert(ctx.data.items.len <= ctx.options.elements_max);
    for (ctx.data.items[active.control_start..]) |*data| {
        if (data.id != control.id) continue;
        data.label = active.label;
        break;
    }
    if (active.disabled) return;
    if (active.invalid and form.first_invalid == .none) form.first_invalid = control.id;
    if (control.submitted or take_enter(ctx, src, control.id)) form.enter = true;
}

fn take_enter(ctx: *Context, src: SourceLocation, control: ids.Id) bool {
    if (ctx.focus != control or ctx.composing_at_begin) return false;
    var taken = false;
    const events = ctx.frame_events();
    std.debug.assert(events.len <= ctx.options.events_max);
    for (events) |*event| {
        if (event.handled or event.data != .key) continue;
        const key = event.data.key;
        if (key.code != .enter or !key.mods.is_none()) continue;
        ctx.handle(event, src);
        taken = true;
    }
    return taken;
}

/// Draw and close the submit row. An invalid submit moves focus instead of returning true.
pub fn form_end(form: *const Form, ctx: *Context, src: SourceLocation, submit: Submit) Error!bool {
    std.debug.assert(form.active == null);
    std.debug.assert(ctx.scope.items[ctx.scope.items.len - 1] == form.id);
    defer ctx.close();
    _ = try element.box_begin(ctx, src, .{ .width = .grow, .gap = .md });
    defer ctx.close();
    if (form.label_width) |width| {
        _ = try element.box_begin(ctx, @src(), .{ .width = .{ .fixed = width } });
        ctx.close();
    }
    const disabled = submit.disabled or form.disabled;
    const clicked = try buttons.button(ctx, @src(), submit.label, .{
        .tag = submit.tag,
        .variant = .primary,
        .disabled = disabled,
        .tab_index = form.tab_index,
    });
    if (disabled or !(clicked or form.enter)) return false;
    if (form.first_invalid == .none) return true;
    ctx.focus_from_keyboard(form.first_invalid, src);
    return false;
}
