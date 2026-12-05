//! A controlled modal: the caller owns its open flag and builds its contents between begin/end.

const std = @import("std");
const Button = @import("button.zig");
const command = @import("../command.zig");
const context = @import("../context.zig");
const element = @import("../element.zig");
const id_file = @import("../id.zig");
const layer = @import("../layer.zig");
const metrics = @import("../metrics.zig");

const Context = context.Context;
const Error = context.Error;
const Id = id_file.Id;
const SourceLocation = std.lang.SourceLocation;
const assert = std.debug.assert;

pub const CloseCause = enum { escape, outside_press, programmatic, action, cancel };

pub const Result = struct {
    /// If non-null, build the body and call `end`.
    card: ?Id = null,
    closed: ?CloseCause = null,
};

/// A controlled modal, chained: `Dialog.new().title("Quit?").width(420)`, then
/// `begin(ctx, @src(), &open)`; if the result has a card, the body, then `end(ctx)` on the same
/// value. `sheet` makes it span one edge of the frame. Call `begin` even when closed, so a
/// programmatic close can return the focus to the opener.
pub const Dialog = struct {
    options: Options = .{},
    /// Non-null: a sheet on this edge.
    side_sheet: ?Sheet = null,

    pub const Sheet = struct {
        edge: Edge = .right,
        size: SheetSize = .{ .percent = 0.4 },
    };

    pub fn new() Dialog {
        return .{};
    }

    pub fn key(dialog: Dialog, value: id_file.Key) Dialog {
        var next = dialog;
        next.options.key = value;
        return next;
    }

    pub fn tag(dialog: Dialog, value: []const u8) Dialog {
        var next = dialog;
        next.options.tag = value;
        return next;
    }

    pub fn disabled(dialog: Dialog, value: bool) Dialog {
        var next = dialog;
        next.options.disabled = value;
        return next;
    }

    pub fn tab_index(dialog: Dialog, value: u16) Dialog {
        var next = dialog;
        next.options.tab_index = value;
        return next;
    }

    pub fn title(dialog: Dialog, value: []const u8) Dialog {
        var next = dialog;
        next.options.title = value;
        return next;
    }

    pub fn close_on_escape(dialog: Dialog, value: bool) Dialog {
        var next = dialog;
        next.options.close_on_escape = value;
        return next;
    }

    pub fn close_on_outside_press(dialog: Dialog, value: bool) Dialog {
        var next = dialog;
        next.options.close_on_outside_press = value;
        return next;
    }

    /// Null: 360 pixels at scale 1, or 36 cells. The width is capped to the frame.
    pub fn width(dialog: Dialog, value: ?f32) Dialog {
        var next = dialog;
        next.options.width = value;
        return next;
    }

    /// Fill the viewport except for an equal margin at each edge.
    pub fn inset_size(m: *const metrics.Metrics, token: metrics.Space) metrics.Size {
        const frame = m.size;
        const margin: f32 = @floatFromInt(m.space(token));
        const gap = @min(margin, @floor(@min(frame.width, frame.height) / 4));
        return .{ .width = frame.width - 2 * gap, .height = frame.height - 2 * gap };
    }

    /// `inset_size`, capped to `cap` when non-null.
    pub fn inset_size_capped(
        m: *const metrics.Metrics,
        token: metrics.Space,
        cap: ?metrics.Size,
    ) metrics.Size {
        var size = inset_size(m, token);
        if (cap) |limit| {
            size.width = @min(size.width, limit.width);
            size.height = @min(size.height, limit.height);
        }
        return size;
    }

    pub fn inset(dialog: Dialog, value: metrics.Space) Dialog {
        var next = dialog;
        next.options.inset = value;
        return next;
    }

    /// Cap an inset modal to at most `value` in layout units.
    pub fn max_size(dialog: Dialog, value: metrics.Size) Dialog {
        assert(value.width > 0 and value.height > 0);
        var next = dialog;
        next.options.max_size = value;
        return next;
    }

    pub fn padding(dialog: Dialog, value: metrics.Space) Dialog {
        var next = dialog;
        next.options.padding = value;
        return next;
    }

    /// The element that gets the focus back on close. Null: the focus when it opens.
    pub fn opener(dialog: Dialog, value: ?Id) Dialog {
        var next = dialog;
        next.options.opener = value;
        return next;
    }

    /// Null focuses the dialog itself until the first Tab or press.
    pub fn initial_focus(dialog: Dialog, value: ?Id) Dialog {
        var next = dialog;
        next.options.initial_focus = value;
        return next;
    }

    /// Span one edge of the frame instead of a centred card.
    pub fn sheet(dialog: Dialog, value: Sheet) Dialog {
        var next = dialog;
        next.side_sheet = value;
        return next;
    }

    pub fn begin(dialog: Dialog, ctx: *Context, src: SourceLocation, open: *bool) Error!Result {
        const id = try ctx.make_id(src, dialog.options.key);
        const state = try ctx.state(ModalState, id, 0, .{});
        return modal_begin(ctx, src, id, open, state, dialog.options, dialog.side_sheet);
    }

    pub fn end(dialog: Dialog, ctx: *Context) void {
        if (dialog.side_sheet != null) ctx.close();
        layer.Overlay.end(ctx);
    }
};

/// A confirmation prompt, chained: `AlertDialog.new("This cannot be undone.").action("Discard")
/// .destructive()`, then `show(ctx, @src(), &open)` reports accept, cancel or dismissal.
pub const AlertDialog = struct {
    frame: Dialog = Dialog.new().close_on_outside_press(false),
    message: []const u8 = "",
    mark: command.Icon = .circle_alert,
    action_label: []const u8 = "Confirm",
    cancel_label: []const u8 = "Cancel",
    action_tag: []const u8 = "",
    cancel_tag: []const u8 = "",
    is_destructive: bool = false,
    /// Remove Cancel and keep Escape and outside presses from dismissing the alert.
    locked: bool = false,

    pub fn new(message: []const u8) AlertDialog {
        return .{ .message = message };
    }

    /// The modal around the prompt: its tag, title and dismissals.
    pub fn dialog(alert: AlertDialog, value: Dialog) AlertDialog {
        var next = alert;
        next.frame = value;
        return next;
    }

    pub fn icon(alert: AlertDialog, value: command.Icon) AlertDialog {
        var next = alert;
        next.mark = value;
        return next;
    }

    pub fn action(alert: AlertDialog, label: []const u8, button_tag: []const u8) AlertDialog {
        var next = alert;
        next.action_label = label;
        next.action_tag = button_tag;
        return next;
    }

    pub fn cancel(alert: AlertDialog, label: []const u8, button_tag: []const u8) AlertDialog {
        var next = alert;
        next.cancel_label = label;
        next.cancel_tag = button_tag;
        return next;
    }

    pub fn destructive(alert: AlertDialog, value: bool) AlertDialog {
        var next = alert;
        next.is_destructive = value;
        return next;
    }

    pub fn prevent_close(alert: AlertDialog, value: bool) AlertDialog {
        var next = alert;
        next.locked = value;
        return next;
    }

    /// Draw the prompt and report its accept, cancel, or dismissal cause.
    pub fn show(
        alert: AlertDialog,
        ctx: *Context,
        src: SourceLocation,
        open: *bool,
    ) Error!?CloseCause {
        var options = alert.frame.options;
        if (alert.locked) {
            options.close_on_escape = false;
            options.close_on_outside_press = false;
        }
        const id = try ctx.make_id(src, options.key);
        const state = try ctx.state(ModalState, id, 0, .{});
        const result = try modal_begin(ctx, src, id, open, state, options, null);
        const card = result.card orelse return result.closed;
        const choice = try alert_body(ctx, card, alert);
        if (choice != null) {
            open.* = false;
            restore(ctx, state, src);
        }
        return choice;
    }
};

const Options = struct {
    key: id_file.Key = .none,
    tag: []const u8 = "",
    disabled: bool = false,
    tab_index: u16 = 0,
    title: []const u8 = "",
    close_on_escape: bool = true,
    close_on_outside_press: bool = true,
    /// Null: 360 pixels at scale 1, or 36 cells. The width is capped to the frame.
    width: ?f32 = null,
    inset: ?metrics.Space = null,
    max_size: ?metrics.Size = null,
    padding: metrics.Space = .md,
    /// Null saves the element that has focus when the dialog opens.
    opener: ?Id = null,
    /// Null focuses the dialog itself until the first Tab or press.
    initial_focus: ?Id = null,
};

pub const Edge = enum { left, right, top, bottom };
pub const SheetSize = union(enum) { percent: f32, fixed: f32 };

const ModalState = struct {
    opener: Id = .none,
    card: Id = .none,
    scrim_pressed: bool = false,
    was_open: bool = false,
    priority: layer.Layer = .modal,
};

// Parent modals build first. Only the front modal from the last layout takes dismissals.
const ModalOrder = struct {
    frame: u64 = std.math.maxInt(u64),
    previous: Id = .none,
    top: Id = .none,
};

fn alert_body(ctx: *Context, card: Id, options: AlertDialog) Error!?CloseCause {
    defer layer.Overlay.end(ctx);
    _ = try element.box_begin(ctx, @src(), .{ .gap = .sm });
    {
        defer element.box_end(ctx);
        const icon = if (options.mark != .none)
            try element.label(ctx, @src(), options.mark.glyph(), .{
                .icon = options.mark,
                .color = if (options.is_destructive) .danger else .accent,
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
    if (!options.locked and options.cancel_label.len != 0) {
        const cancel_options: Button.Options = .{ .tag = options.cancel_tag };
        if (try Button.draw(ctx, @src(), options.cancel_label, cancel_options)) return .cancel;
    }
    if (try Button.draw(ctx, @src(), options.action_label, .{
        .tag = options.action_tag,
        .variant = if (options.is_destructive) .danger else .primary,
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
    options: Options,
    sheet: ?Dialog.Sheet,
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
        .fill = .raised,
        .border = .thin,
        .radius = .card,
        .clip_x = true,
        .clip_y = true,
    };
    if (options.inset) |token| {
        const size = Dialog.inset_size_capped(&ctx.metrics, token, options.max_size);
        card_options.width = .{ .fixed = size.width };
        card_options.height = .{ .fixed = size.height };
        card_options.clip_x = false;
        card_options.clip_y = false;
        card_options.fill = .background;
        card_options.gap = .none;
    }
    const outer = try layer.Overlay.new()
        .layer(priority)
        .placement(.center)
        .backdrop()
        .trap(true)
        .shadow(sheet == null)
        .card(if (sheet) |spec| sheet_holder(frame, spec.edge, id) else card_options)
        .begin(ctx, src);
    errdefer layer.Overlay.end(ctx);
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
    state: *ModalState,
    options: Options,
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
                if (options.inset != null and !options.close_on_escape) continue;
                ctx.handle(event, src);
                if (options.close_on_escape) return .escape;
            },
            .mouse => |mouse| {
                if (options.inset != null and mouse.button == .left) {
                    const bounds = box orelse continue;
                    const outside = !bounds.contains(mouse.position) and
                        !above_modal(ctx, state.priority, mouse.position);
                    const armed = state.scrim_pressed;
                    state.scrim_pressed = mouse.action == .press and outside;
                    if (outside) ctx.handle(event, src);
                    if (armed and outside and mouse.action == .release and
                        options.close_on_outside_press) return .outside_press;
                    continue;
                }
                if (options.inset != null or mouse.action != .press) continue;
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
