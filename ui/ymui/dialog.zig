//! A controlled modal: the caller owns its open flag and builds its contents between begin/end.

const std = @import("std");
const buttons = @import("buttons.zig");
const command = @import("command.zig");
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

pub const CloseCause = enum { escape, outside_press, programmatic, action, cancel };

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
    /// Null focuses the dialog itself until the first Tab or press.
    initial_focus: ?Id = null,
};

pub const Edge = enum { left, right, top, bottom };
pub const SheetSize = union(enum) { percent: f32, fixed: f32 };
pub const SheetOptions = struct {
    dialog: DialogOptions = .{},
    edge: Edge = .right,
    size: SheetSize = .{ .percent = 0.4 },
};

pub const AlertDialogOptions = struct {
    dialog: DialogOptions = .{ .close_on_outside_press = false },
    message: []const u8 = "",
    icon: command.Icon = .circle_alert,
    action: []const u8 = "Confirm",
    cancel: []const u8 = "Cancel",
    action_tag: []const u8 = "",
    cancel_tag: []const u8 = "",
    destructive: bool = false,
    /// Remove Cancel and keep Escape and outside presses from dismissing the alert.
    prevent_close: bool = false,
};

const ModalState = struct {
    opener: Id = .none,
    card: Id = .none,
    was_open: bool = false,
    priority: layer.Layer = .modal,
};

// Parent modals build first. Only the front modal from the last layout takes dismissals.
const ModalOrder = struct {
    frame: u64 = std.math.maxInt(u64),
    previous: Id = .none,
    top: Id = .none,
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
    return modal_begin(ctx, src, id, open, state, options, null);
}

/// The sheet spans one edge of the frame. If `card` is non-null, call `sheet_end`.
pub fn sheet_begin(
    ctx: *Context,
    src: SourceLocation,
    open: *bool,
    options: SheetOptions,
) Error!Result {
    const id = try ctx.make_id(src, options.dialog.key);
    const state = try ctx.state(ModalState, id, 0, .{});
    return modal_begin(ctx, src, id, open, state, options.dialog, options);
}

pub fn sheet_end(ctx: *Context) void {
    ctx.close();
    layer.layer_end(ctx);
}

/// Draw a confirmation prompt and report its accept, cancel, or dismissal cause.
pub fn alert_dialog(
    ctx: *Context,
    src: SourceLocation,
    open: *bool,
    options: AlertDialogOptions,
) Error!?CloseCause {
    var dialog = options.dialog;
    if (options.prevent_close) {
        dialog.close_on_escape = false;
        dialog.close_on_outside_press = false;
    }
    const id = try ctx.make_id(src, dialog.key);
    const state = try ctx.state(ModalState, id, 0, .{});
    const result = try modal_begin(ctx, src, id, open, state, dialog, null);
    const card = result.card orelse return result.closed;
    const choice = try alert_body(ctx, card, options);
    if (choice != null) {
        open.* = false;
        restore(ctx, state, src);
    }
    return choice;
}

fn alert_body(ctx: *Context, card: Id, options: AlertDialogOptions) Error!?CloseCause {
    defer dialog_end(ctx);
    _ = try element.box_begin(ctx, @src(), .{ .gap = .sm });
    {
        defer element.box_end(ctx);
        const icon = if (options.icon != .none)
            try element.label(ctx, @src(), options.icon.glyph(), .{
                .icon = options.icon,
                .color = if (options.destructive) .danger else .accent,
            })
        else
            null;
        if (options.message.len != 0) {
            const message = try element.label(ctx, @src(), options.message, .{});
            if (icon) |mark| ctx.align_icon_to_label(mark, message);
        }
    }
    _ = try element.box_begin(ctx, @src(), .{ .width = .grow, .align_x = .end, .gap = .sm });
    defer element.box_end(ctx);
    if (!options.prevent_close and options.cancel.len != 0) {
        if (try buttons.button(ctx, @src(), options.cancel, .{ .tag = options.cancel_tag })) {
            return .cancel;
        }
    }
    if (try buttons.button(ctx, @src(), options.action, .{
        .tag = options.action_tag,
        .variant = if (options.destructive) .danger else .primary,
    })) return .action;
    if (ctx.focus == card) {
        const events = ctx.frame_events();
        assert(events.len <= ctx.options.events_max);
        for (events) |*input| {
            if (input.handled or input.data != .key) continue;
            const key = input.data.key;
            if (key.code != .enter or !key.mods.is_none()) continue;
            ctx.handle(input, @src());
            return .action;
        }
    }
    return null;
}

fn modal_begin(
    ctx: *Context,
    src: SourceLocation,
    id: Id,
    open: *bool,
    state: *ModalState,
    options: DialogOptions,
    sheet: ?SheetOptions,
) Error!Result {
    if (!open.* or options.disabled) {
        if (!state.was_open) return .{};
        restore(ctx, state, src);
        return .{ .closed = .programmatic };
    }
    const order = try ctx.state(ModalOrder, .none, 2, .{});
    if (order.frame != ctx.frame_index) {
        order.previous = if (order.frame +| 1 == ctx.frame_index) order.top else .none;
        order.frame = ctx.frame_index;
        order.top = .none;
    }
    if (state.was_open) {
        if (order.previous == .none or order.previous == id) {
            if (dismiss(ctx, src, state, options)) |cause| {
                open.* = false;
                restore(ctx, state, src);
                return .{ .closed = cause };
            }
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
    const priority: layer.Layer = switch (ctx.layer) {
        .page, .toast, .menu => .modal,
        .modal => .tooltip,
        .tooltip, .drag_preview => .drag_preview,
    };
    const frame = ctx.metrics.size;
    var card_options: element.BoxOptions = .{
        .key = .{ .number = @backingInt(id) },
        .tag = options.tag,
        .semantic = .dialog,
        .accessible_label = options.title,
        .direction = .column,
        .width = .{ .fixed = @min(width, frame.width) },
        .height_max = frame.height,
        .padding = options.padding,
        .gap = .sm,
        .fill = .surface,
        .border = .thin,
        .radius = .card,
        .clip_x = true,
        .clip_y = true,
    };
    const outer = try layer.layer_begin(ctx, src, .{
        .layer = priority,
        .placement = .center,
        .backdrop = true,
        .trap = true,
        .shadow = sheet == null,
        .card = if (sheet) |spec| sheet_holder(frame, spec.edge, id) else card_options,
    });
    errdefer layer.layer_end(ctx);
    const card = if (sheet) |spec| inner: {
        const across = spec.edge == .left or spec.edge == .right;
        const extent = if (across) frame.width else frame.height;
        const depth = sheet_depth(spec.size, extent);
        card_options.width = .{ .fixed = if (across) depth else frame.width };
        card_options.height = .{ .fixed = if (across) frame.height else depth };
        card_options.radius = .none;
        card_options.popup_shadow = true;
        break :inner try element.box_begin(ctx, @src(), card_options);
    } else outer;
    errdefer if (sheet != null) ctx.close();
    if (options.title.len != 0) {
        _ = try element.label(ctx, @src(), options.title, .{ .role = .h3, .color = .strong });
    }
    if (!state.was_open) ctx.focus = options.initial_focus orelse card;
    if (ctx.focus == .none) ctx.focus = card;
    state.card = card;
    state.was_open = true;
    state.priority = priority;
    order.top = id;
    return .{ .card = card };
}

fn sheet_holder(frame: metrics.Size, edge: Edge, id: Id) element.BoxOptions {
    return .{
        .key = .{ .number = @backingInt(id) },
        .width = .{ .fixed = frame.width },
        .height = .{ .fixed = frame.height },
        .align_x = if (edge == .right) .end else .start,
        .align_y = if (edge == .bottom) .end else .start,
    };
}

fn sheet_depth(size: SheetSize, extent: f32) f32 {
    switch (size) {
        .percent => |part| {
            assert(part > 0 and part <= 1);
            return @round(part * extent);
        },
        .fixed => |depth| {
            assert(std.math.isFinite(depth) and depth > 0);
            return @min(depth, extent);
        },
    }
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
    state: *const ModalState,
    options: DialogOptions,
) ?CloseCause {
    const box = ctx.box_of(state.card);
    const events = ctx.frame_events();
    assert(events.len <= ctx.options.events_max);
    for (events) |*event| {
        if (event.handled) continue;
        switch (event.data) {
            .key => |key| {
                if (key.code != .escape or !key.mods.is_none()) continue;
                if (above_modal(ctx, state.priority, null)) continue;
                ctx.handle(event, src);
                if (options.close_on_escape) return .escape;
            },
            .mouse => |mouse| {
                if (mouse.action != .press) continue;
                if (above_modal(ctx, state.priority, mouse.position)) continue;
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
        if (above_modal(ctx, state.priority, focus.position)) continue;
        if (box) |bounds| {
            if (bounds.contains(focus.position)) continue;
        }
        focus.handled = true;
    }
    return null;
}

fn above_modal(ctx: *const Context, priority: layer.Layer, point: ?metrics.Point) bool {
    assert(ctx.occluders.items.len <= ctx.options.layers_max);
    for (ctx.occluders.items) |cover| {
        if (cover.layer.z() <= priority.z()) continue;
        if (point) |position| {
            if (!cover.box.contains(position)) continue;
        }
        return true;
    }
    return false;
}
