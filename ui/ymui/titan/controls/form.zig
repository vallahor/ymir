//! A layout and submit scope for fields. Keep this value for one frame only:
//!
//! `var form = try Form.new(key).label_width(w).begin(ctx, @src());`, then
//! `form.field_begin(ctx, @src(), field)` and `form.field_end(...)` per control, then
//! `form.end(ctx, @src(), .{})`, true on a valid submit.

const Form = @This();
const std = @import("std");
const Button = @import("kit_button.zig");
const context = @import("ymui").context;
const element = @import("ymui").element;
const Field = @import("field.zig");
const ids = @import("ymui").id;
const Span = @import("ymui").event.Span;

const Context = context.Context;
const Error = context.Error;
const SourceLocation = std.lang.SourceLocation;

key: ids.Key = .none,
look: Look = .{},
/// Set by `begin`.
id: ids.Id = .none,
active: ?Active = null,
first_invalid: ids.Id = .none,
enter: bool = false,

const Active = struct {
    label: Span,
    control_start: u32,
    invalid: bool,
    disabled: bool,
};

const Look = struct {
    tag: []const u8 = "",
    disabled: bool = false,
    tab_index: u16 = 0,
    width: element.Sizing = .grow,
    /// Null stacks the label and notes with their control. Otherwise the label and notes
    /// occupy a leading column with this fixed width in the frame's unit.
    label_width: ?f32 = null,
};

pub const Row = struct { invalid: bool, disabled: bool };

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

pub fn new(key: ids.Key) Form {
    return .{ .key = key };
}

pub fn tag(form: Form, name: []const u8) Form {
    var next = form;
    next.look.tag = name;
    return next;
}

/// Disables every field and the submit button.
pub fn disabled(form: Form, flag: bool) Form {
    var next = form;
    next.look.disabled = flag;
    return next;
}

pub fn tab_index(form: Form, index: u16) Form {
    var next = form;
    next.look.tab_index = index;
    return next;
}

pub fn width(form: Form, sizing: element.Sizing) Form {
    var next = form;
    next.look.width = sizing;
    return next;
}

/// A leading column of this width for the labels and notes; null stacks them.
pub fn label_width(form: Form, column: ?f32) Form {
    var next = form;
    next.look.label_width = column;
    return next;
}

/// Open the form. Keep the result for this frame and close it with `end`.
pub fn begin(form: Form, ctx: *Context, src: SourceLocation) Error!Form {
    std.debug.assert(form.id == .none);
    if (form.look.label_width) |column| {
        std.debug.assert(std.math.isFinite(column) and column > 0);
    }
    var opened = form;
    opened.id = try element.box_begin(ctx, src, .{
        .key = form.key,
        .tag = form.look.tag,
        .semantic = .group,
        .direction = .column,
        .width = form.look.width,
        .gap = .md,
    });
    return opened;
}

/// Open a row for one control. Pass the returned flags to its options.
pub fn field_begin(
    form: *Form,
    ctx: *Context,
    src: SourceLocation,
    field: Field,
) Error!Row {
    std.debug.assert(form.active == null);
    const item = field.disabled(field.look.disabled or form.look.disabled);
    const label = try ctx.add_text(item.look.label);
    const invalid = if (form.look.label_width) |column|
        try horizontal(ctx, src, item, column)
    else
        (try item.begin(ctx, src)).invalid;
    std.debug.assert(ctx.data.items.len <= ctx.options.elements_max);
    form.active = .{
        .control_start = @intCast(ctx.data.items.len),
        .label = label,
        .invalid = invalid,
        .disabled = item.look.disabled,
    };
    return .{ .invalid = invalid, .disabled = item.look.disabled };
}

fn horizontal(
    ctx: *Context,
    src: SourceLocation,
    item: Field,
    column: f32,
) Error!bool {
    _ = try element.box_begin(ctx, src, .{
        .key = item.key,
        .tag = item.look.tag,
        .width = .grow,
        .gap = .md,
        .semantic = .group,
    });
    errdefer ctx.close();
    _ = try element.box_begin(ctx, @src(), .{ .width = .{ .fixed = column } });
    defer ctx.close();
    var label = item.tag("");
    label.key = .none;
    const opened = try label.begin(ctx, @src());
    Field.end(ctx);
    return opened.invalid;
}

/// Associate the label with the actual control and keep the first enabled invalid ID.
pub fn field_end(form: *Form, ctx: *Context, src: SourceLocation, control: Control) void {
    std.debug.assert(control.id != .none);
    const active = form.active.?;
    form.active = null;
    if (form.look.label_width == null) Field.end(ctx) else ctx.close();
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
pub fn end(form: *const Form, ctx: *Context, src: SourceLocation, submit: Submit) Error!bool {
    std.debug.assert(form.active == null);
    std.debug.assert(ctx.scope.items[ctx.scope.items.len - 1] == form.id);
    defer ctx.close();
    _ = try element.box_begin(ctx, src, .{ .width = .grow, .gap = .md });
    defer ctx.close();
    if (form.look.label_width) |column| {
        _ = try element.box_begin(ctx, @src(), .{ .width = .{ .fixed = column } });
        ctx.close();
    }
    const off = submit.disabled or form.look.disabled;
    const clicked = try Button.draw(ctx, @src(), submit.label, .{
        .tag = submit.tag,
        .variant = .primary,
        .disabled = off,
        .tab_index = form.look.tab_index,
    });
    if (off or !(clicked or form.enter)) return false;
    if (form.first_invalid == .none) return true;
    ctx.focus_from_keyboard(form.first_invalid, src);
    return false;
}
