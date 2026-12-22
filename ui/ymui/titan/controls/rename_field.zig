//! Edits a name in place of its label: the text keeps its x and its line, and the frame draws
//! around it without room of its own. The field takes the focus and selects the name. Enter or a
//! press elsewhere commits, Escape cancels.
//! `switch (try RenameField.show(ctx, @src(), &name, .{ .label = "Session name" })) { ... }`

const std = @import("std");
const context = @import("ymui").context;
const element = @import("ymui").element;
const id_file = @import("ymui").id;
const metrics = @import("ymui").metrics;
const TextField = @import("text_field.zig");

const assert = std.debug.assert;
const Context = context.Context;
const Error = context.Error;
const SourceLocation = std.lang.SourceLocation;

pub const Options = struct {
    key: id_file.Key = .none,
    tag: []const u8 = "",
    /// The accessible name of the field.
    label: []const u8,
    /// The role of the label that the field replaces.
    role: metrics.TextRole = .ui,
    max_length: ?u32 = null,
};

pub const Response = enum(u8) {
    editing,
    /// Take the text of the buffer; an empty name is for the caller to refuse.
    commit,
    /// Put the old name back.
    cancel,
};

const Stage = enum(u8) { opening, focused };

pub fn show(
    ctx: *Context,
    src: SourceLocation,
    name: *TextField.TextBuffer,
    options: Options,
) Error!Response {
    assert(options.label.len > 0);
    const frame = try ctx.make_id(src, options.key);
    const stage = try ctx.state(Stage, frame, 0, .opening);
    const opening = stage.* == .opening;
    try element.box_open(ctx, frame, .{
        .width = .grow,
        .align_y = .center,
        .fill = .input,
        .border = if (ctx.metrics.unit == .pixel) .thin else .none,
        .border_color = .border_focus,
        .overlay_border = true,
        .radius = .inner,
    });
    defer ctx.close();
    const input_src = @src();
    const input_id = id_file.make(frame, input_src, .none);
    const cancelled = ctx.focus == input_id and take_escape(ctx, src);
    var field = TextField.new(.none).value(name).embedded(true).embedded_padding(.none);
    field.look.tag = options.tag;
    field.look.accessible_label = options.label;
    field.look.role = options.role;
    field.look.max_length = options.max_length;
    if (opening) field.look.focus = true;
    var input = try field.show(ctx, input_src);
    if (opening and input.focused) {
        try input.apply(ctx, name, field.look, .select_all);
        stage.* = .focused;
        ctx.refresh(src);
    }
    const response: Response = if (cancelled)
        .cancel
    else if (input.submitted or (!opening and !input.focused))
        .commit
    else
        .editing;
    // The next rename with this id starts from the first stage.
    if (response != .editing) stage.* = .opening;
    return response;
}

fn take_escape(ctx: *Context, src: SourceLocation) bool {
    if (ctx.composing_at_begin or ctx.composition()[0].len != 0) return false;
    const events = ctx.frame_events();
    assert(events.len <= ctx.options.events_max);
    for (events) |*event| {
        if (event.handled or event.data != .key) continue;
        const key = event.data.key;
        if (key.code != .escape or !key.mods.is_none()) continue;
        ctx.handle(event, src);
        return true;
    }
    return false;
}
