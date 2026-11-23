//! A controlled modal: the caller owns its open flag and builds its contents between begin/end.

const std = @import("std");
const context = @import("context.zig");
const element = @import("element.zig");
const id_file = @import("id.zig");
const layer = @import("layer.zig");
const metrics = @import("metrics.zig");

const Context = context.Context;
const Error = context.Error;
const Id = id_file.Id;
const SourceLocation = std.lang.SourceLocation;
const assert = std.debug.assert;

pub const CloseCause = enum { escape, outside_press, programmatic };

pub const Result = struct {
    /// If non-null, build the body and call `dialog_end`.
    card: ?Id = null,
    closed: ?CloseCause = null,
};

pub const DialogOptions = struct {
    key: id_file.Key = .none,
    tag: []const u8 = "",
    disabled: bool = false,
    tab_index: u16 = 0,
    title: []const u8 = "",
    close_on_escape: bool = true,
    close_on_outside_press: bool = true,
    /// Null: 360 pixels at scale 1, or 36 cells. The width is capped to the frame.
    width: ?f32 = null,
    padding: metrics.Space = .md,
    /// Null saves the element that has focus when the dialog opens.
    opener: ?Id = null,
};

const ModalState = struct {
    opener: Id = .none,
    card: Id = .none,
    was_open: bool = false,
};

/// Call even when closed, so a programmatic close can return the focus to the opener.
pub fn dialog_begin(
    ctx: *Context,
    src: SourceLocation,
    open: *bool,
    options: DialogOptions,
) Error!Result {
    const id = try ctx.make_id(src, options.key);
    const state = try ctx.state(ModalState, id, 0, .{});
    if (!open.* or options.disabled) {
        if (!state.was_open) return .{};
        restore(ctx, state, src);
        return .{ .closed = .programmatic };
    }
    if (state.was_open) {
        if (dismiss(ctx, src, state.card, options)) |cause| {
            open.* = false;
            restore(ctx, state, src);
            return .{ .closed = cause };
        }
    } else {
        state.opener = options.opener orelse ctx.focus;
        ctx.capture_release(ctx.capture);
        ctx.drop_presses(src);
        ctx.refresh(src);
    }
    const default_width = if (ctx.metrics.unit == .pixel) 18 * ctx.metrics.line else 36;
    const width = options.width orelse default_width;
    assert(width > 0);
    const card = try layer.layer_begin(ctx, @src(), .{
        .layer = .modal,
        .placement = .center,
        .backdrop = true,
        .card = .{
            .key = .{ .number = @backingInt(id) },
            .tag = options.tag,
            .semantic = .dialog,
            .accessible_label = options.title,
            .direction = .column,
            .width = .{ .fixed = @min(width, ctx.metrics.size.width) },
            .height_max = ctx.metrics.size.height,
            .padding = options.padding,
            .gap = .sm,
            .fill = .surface,
            .border = .thin,
            .radius = .card,
            .clip_x = true,
            .clip_y = true,
        },
    });
    errdefer layer.layer_end(ctx);
    if (!state.was_open or ctx.focus == .none) ctx.focus = card;
    state.card = card;
    state.was_open = true;
    if (options.title.len != 0) {
        _ = try element.label(ctx, @src(), options.title, .{ .role = .h3, .color = .strong });
    }
    return .{ .card = card };
}

pub fn dialog_end(ctx: *Context) void {
    layer.layer_end(ctx);
}

fn restore(ctx: *Context, state: *ModalState, src: SourceLocation) void {
    assert(state.was_open);
    if (ctx.tabs.restore == state.card) ctx.tabs.restore = .none;
    ctx.focus = state.opener;
    state.* = .{};
    ctx.refresh(src);
}

fn dismiss(
    ctx: *Context,
    src: SourceLocation,
    card: Id,
    options: DialogOptions,
) ?CloseCause {
    const box = ctx.box_of(card);
    const events = ctx.frame_events();
    assert(events.len <= ctx.options.events_max);
    for (events) |*event| {
        if (event.handled) continue;
        switch (event.data) {
            .key => |key| {
                if (key.code != .escape or !key.mods.is_none()) continue;
                ctx.handle(event, src);
                if (options.close_on_escape) return .escape;
            },
            .mouse => |mouse| {
                if (mouse.action != .press) continue;
                if (box) |bounds| {
                    if (bounds.contains(mouse.position)) continue;
                }
                if (options.close_on_outside_press) {
                    ctx.drop_presses(src);
                    return .outside_press;
                }
                ctx.handle(event, src);
            },
            else => {},
        }
    }
    // A blocked scrim press must not clear the current dialog focus.
    assert(ctx.pointer_focus.items.len <= ctx.options.events_max);
    for (ctx.pointer_focus.items) |*focus| {
        if (box) |bounds| {
            if (bounds.contains(focus.position)) continue;
        }
        focus.handled = true;
    }
    return null;
}
