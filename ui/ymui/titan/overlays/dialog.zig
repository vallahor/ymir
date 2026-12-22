//! A controlled modal: the caller owns its open flag and builds its contents between begin/end.

const std = @import("std");
const Button = @import("../controls/kit_button.zig");
const command = @import("ymui").command;
const context = @import("ymui").context;
const drag = @import("ymui").drag;
const element = @import("ymui").element;
const elements = @import("ymui").elements;
const id_file = @import("ymui").id;
const layer = @import("ymui").layer;
const metrics = @import("ymui").metrics;
const scroll = @import("ymui").scroll;

const Context = context.Context;
const Error = context.Error;
const Id = id_file.Id;
const SourceLocation = std.lang.SourceLocation;
const assert = std.debug.assert;
const div = elements.div;

const OPEN_MAX = 4;

pub const CloseCause = enum { escape, outside_press, programmatic, action, cancel };

pub const Result = struct {
    /// If non-null, build the body and call `end`.
    card: ?Id = null,
    closed: ?CloseCause = null,
    /// The clamped card size for this frame when fixed by `inset` or `resizable`.
    size: metrics.Size = .{ .width = 0, .height = 0 },
};

/// A controlled modal, chained: `Dialog.new().title("Quit?").width(420)`, then
/// `begin(ctx, @src(), &open)`; if the result has a card, the body, then `end(ctx)` on the same
/// value. `sheet` makes it span one edge of the frame. Call `begin` even when closed, so a
/// programmatic close can return the focus to the opener.
pub const Dialog = struct {
    options: Options = .{},
    /// Non-null: a sheet on this edge.
    side_sheet: ?Sheet = null,
    /// Caller-owned modal size when resizable.
    resize_size: ?*metrics.Size = null,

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

    /// Whether a dialog above the one that draws now was in front in the last frame. The keys
    /// of the lower dialog wait while it is.
    pub fn is_covered(ctx: *Context) Error!bool {
        const order = try ctx.state(ModalOrder, .none, 2, .{});
        if (order.frame != ctx.frame_index) return false;
        return order.previous != .none and order.previous != order.top;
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

    /// Clamp `desired` to `[min_limit, max_bounds]` in layout units.
    pub fn clamped_size(
        m: *const metrics.Metrics,
        desired: metrics.Size,
        inset_token: ?metrics.Space,
        min_limit: ?metrics.Size,
        max_limit: ?metrics.Size,
    ) metrics.Size {
        var hi = if (inset_token) |token| inset_size(m, token) else m.size;
        if (max_limit) |limit| {
            hi.width = @min(hi.width, limit.width);
            hi.height = @min(hi.height, limit.height);
        }
        const default_min: metrics.Size = if (m.unit == .pixel)
            .{ .width = 10 * m.line, .height = 7 * m.line }
        else
            .{ .width = 20, .height = 8 };
        const lo_raw = min_limit orelse default_min;
        const lo: metrics.Size = .{
            .width = @min(lo_raw.width, hi.width),
            .height = @min(lo_raw.height, hi.height),
        };
        return .{
            .width = std.math.clamp(desired.width, lo.width, hi.width),
            .height = std.math.clamp(desired.height, lo.height, hi.height),
        };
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

    /// Floor a resizable modal to at least `value` in layout units.
    pub fn min_size(dialog: Dialog, value: metrics.Size) Dialog {
        assert(value.width > 0 and value.height > 0);
        var next = dialog;
        next.options.min_size = value;
        return next;
    }

    /// Drag handles on the right, bottom and corner resize the caller-owned `value`.
    pub fn resizable(dialog: Dialog, value: *metrics.Size) Dialog {
        var next = dialog;
        next.resize_size = value;
        return next;
    }

    pub fn resize_tag(dialog: Dialog, value: []const u8) Dialog {
        var next = dialog;
        next.options.resize_tag = value;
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

    /// Enable or disable the automatic scrollable body viewport.
    pub fn scrollable(dialog: Dialog, value: bool) Dialog {
        var next = dialog;
        next.options.scrollable = value;
        return next;
    }

    /// Closes the scrollable body viewport early so subsequent controls render as a pinned footer.
    pub fn end_body(ctx: *Context) void {
        modal_end_body(ctx);
    }

    pub fn begin(dialog: Dialog, ctx: *Context, src: SourceLocation, open: *bool) Error!Result {
        const id = try ctx.make_id(src, dialog.options.key);
        const state = try ctx.state(ModalState, id, 0, .{});
        return modal_begin(
            ctx,
            src,
            id,
            open,
            state,
            dialog.options,
            dialog.side_sheet,
            dialog.resize_size,
        );
    }

    pub fn end(_: Dialog, ctx: *Context) void {
        modal_end(ctx);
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
        const result = try modal_begin(ctx, src, id, open, state, options, null, null);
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
    min_size: ?metrics.Size = null,
    max_size: ?metrics.Size = null,
    resize_tag: []const u8 = "dialog_resize",
    padding: metrics.Space = .md,
    scrollable: ?bool = null,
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
    pending_close: ?CloseCause = null,
    grab_size: metrics.Size = .{ .width = 0, .height = 0 },
    scroll_y: f32 = 0,
    scroll_rem: f32 = 0,
    vbar_grab: f32 = 0,
    footer_height: f32 = 0,
};

const ResizeHandle = enum(u8) { corner, right, bottom };

const OPEN_SLOT_BASE: u32 = 10;

const OpenModal = struct {
    id: Id = .none,
    card_id: Id = .none,
    card_layer: layer.Layer = .modal,
    card_closes: u8 = 0,
    holder_closes: u8 = 0,
    card_trap: bool = true,
    card_dismiss: bool = false,
    close_on_escape: bool = true,
    close_on_outside_press: bool = true,
    is_inset: bool = false,
    body_open: bool = false,
    body_scrolled: bool = false,
    body_clip_id: Id = .none,
    body_pad: f32 = 0,
};

// Parent modals build first. Only the front modal from the last layout takes dismissals.
const ModalOrder = struct {
    frame: u64 = std.math.maxInt(u64),
    previous: Id = .none,
    top: Id = .none,
    open_len: u8 = 0,
};

fn alert_body(ctx: *Context, card: Id, options: AlertDialog) Error!?CloseCause {
    defer modal_end(ctx);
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
    Dialog.end_body(ctx);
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
    resize_size: ?*metrics.Size,
) Error!Result {
    if (!open.* or options.disabled) {
        if (!state.was_open) return .{};
        restore(ctx, state, src);
        return .{ .closed = .programmatic };
    }
    if (state.pending_close) |cause| {
        open.* = false;
        restore(ctx, state, src);
        return .{ .closed = cause };
    }
    const order = try ctx.state(ModalOrder, .none, 2, .{});
    if (order.frame != ctx.frame_index) {
        order.previous = if (order.frame +| 1 == ctx.frame_index) order.top else .none;
        order.frame = ctx.frame_index;
        order.top = .none;
        order.open_len = 0;
    }
    if (order.open_len >= OPEN_MAX) return error.TooDeep;
    var corner_highlighted = false;
    const is_front = order.previous == .none or order.previous == id;
    if (state.was_open) {
        if (is_front) {
            if (sheet == null) if (resize_size) |size_ptr| {
                corner_highlighted = try resize_input(ctx, src, id, state, options, size_ptr);
            };
            if (options.inset != null) {
                if (inset_scrim_dismiss(ctx, src, state, options)) |cause| {
                    open.* = false;
                    restore(ctx, state, src);
                    return .{ .closed = cause };
                }
            }
            if (!options.close_on_escape) {
                if (dismiss_without_escape(ctx, src, state, options)) |cause| {
                    open.* = false;
                    restore(ctx, state, src);
                    return .{ .closed = cause };
                }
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
    var card_width: element.Sizing = .{ .fixed = @min(width, frame.width) };
    var card_height: element.Sizing = .fit;
    var clip = true;
    var fill: command.ColorToken = .raised;
    var gap: metrics.Space = .sm;
    var resolved_size: metrics.Size = .{ .width = 0, .height = 0 };
    if (sheet == null) {
        if (resize_size) |size_ptr| {
            resolved_size = Dialog.clamped_size(
                &ctx.metrics,
                size_ptr.*,
                options.inset,
                options.min_size,
                options.max_size,
            );
            card_width = .{ .fixed = resolved_size.width };
            card_height = .{ .fixed = resolved_size.height };
            if (options.inset != null) {
                clip = false;
                fill = .background;
                gap = .none;
            }
        } else if (options.inset) |token| {
            resolved_size = Dialog.inset_size_capped(&ctx.metrics, token, options.max_size);
            card_width = .{ .fixed = resolved_size.width };
            card_height = .{ .fixed = resolved_size.height };
            clip = false;
            fill = .background;
            gap = .none;
        }
    }
    const backdrop_id = try ctx.make_id(src, .{ .text = "backdrop" });
    var tree = elements.open(ctx);
    defer tree.close();
    // Non-passthrough anchored layer pushes occlusion and z-stacking; Element.trap() traps Tab.
    var backdrop = try tree.begin(ctx, div()
        .with_id(backdrop_id)
        .anchored()
        .left(0)
        .top(0)
        .layer(priority)
        .w(.{ .fixed = frame.width })
        .h(.{ .fixed = frame.height })
        .bg(.scrim)
        .items_center()
        .justify_center());
    errdefer backdrop.end(ctx);

    var holder_tree: ?elements.Tree = null;
    if (sheet) |spec| {
        const holder_id = try ctx.make_id(src, .{ .number = @backingInt(id) });
        var holder_div = div()
            .with_id(holder_id)
            .w(.{ .fixed = frame.width })
            .h(.{ .fixed = frame.height });
        if (spec.edge == .right) holder_div = holder_div.justify_end();
        if (spec.edge == .bottom) holder_div = holder_div.items_end();
        holder_tree = try backdrop.begin(ctx, holder_div);
    }
    errdefer if (holder_tree) |holder| holder.end(ctx);

    const card_id = if (sheet != null)
        try ctx.make_id(@src(), .{ .number = @backingInt(id) })
    else
        try ctx.make_id(src, .{ .number = @backingInt(id) });
    var card_div = div()
        .with_id(card_id)
        .tag(options.tag)
        .semantic(.dialog)
        .accessible_label(options.title)
        .flex_col()
        .p(options.padding)
        .gap(gap)
        .bg(fill)
        .border(.thin)
        .border_color(.border)
        .layer(priority)
        .popup_shadow()
        .trap();
    if (sheet) |spec| {
        const across = spec.edge == .left or spec.edge == .right;
        const extent = if (across) frame.width else frame.height;
        const depth = sheet_depth(spec.size, extent);
        card_div = card_div
            .w(.{ .fixed = if (across) depth else frame.width })
            .h(.{ .fixed = if (across) frame.height else depth })
            .rounded(.none)
            .overflow_hidden();
    } else {
        card_div = card_div
            .w(card_width)
            .h(card_height)
            .max_h(frame.height)
            .rounded(.card);
        if (clip) card_div = card_div.overflow_hidden();
    }
    // Escape closes through Element.dismiss_outside where the dialog allows it.
    if (state.was_open and options.close_on_escape) {
        card_div = card_div.dismiss_outside();
    }
    const card_tree = if (holder_tree) |*holder|
        try holder.begin(ctx, card_div)
    else
        try backdrop.begin(ctx, card_div);
    errdefer card_tree.end(ctx);

    const card = card_tree.id;
    const slot = try ctx.state(OpenModal, .none, OPEN_SLOT_BASE + order.open_len, .{});
    slot.* = .{
        .id = id,
        .card_id = card_tree.id,
        .card_layer = card_tree.layer,
        .card_closes = card_tree.closes,
        .holder_closes = if (holder_tree) |holder| holder.closes else 0,
        .card_trap = card_tree.trap,
        .card_dismiss = card_tree.dismiss_outside,
        .close_on_escape = options.close_on_escape,
        .close_on_outside_press = options.close_on_outside_press,
        .is_inset = options.inset != null,
    };
    order.open_len += 1;

    if (sheet == null and resize_size != null) {
        try draw_resize_grip(ctx, priority, options.resize_tag, corner_highlighted);
    }
    if (options.title.len != 0) {
        _ = try element.label(ctx, @src(), options.title, .{ .role = .h3, .color = .strong });
    }
    const use_scroll = options.scrollable orelse
        (sheet == null and options.inset == null and resize_size == null);
    if (use_scroll) {
        const body_max_h = dialog_body_max_height(ctx, options, state.footer_height, gap);
        const clip_id = try open_dialog_body(ctx, src, card, state, body_max_h, gap);
        slot.body_open = true;
        slot.body_scrolled = true;
        slot.body_clip_id = clip_id;
        const pad_px = ctx.metrics.space(options.padding) + ctx.metrics.border(.thin);
        slot.body_pad = @floatFromInt(pad_px);
    }
    if (!state.was_open) ctx.focus = options.initial_focus orelse card;
    if (ctx.focus == .none) ctx.focus = card;
    state.card = card;
    state.was_open = true;
    state.priority = priority;
    order.top = id;
    return .{ .card = card, .size = resolved_size };
}

fn resize_input(
    ctx: *Context,
    src: SourceLocation,
    id: Id,
    state: *ModalState,
    options: Options,
    size_ptr: *metrics.Size,
) Error!bool {
    const bounds = ctx.box_of(state.card) orelse return false;
    const priority = state.priority;
    const m = &ctx.metrics;
    const corner_extent: f32 = if (m.unit == .pixel) m.gap(.xl) else 1;
    const edge_extent: f32 = if (m.unit == .pixel) m.gap(.toolbar_pad) else 1;
    const corner_w = @min(corner_extent, bounds.width);
    const corner_h = @min(corner_extent, bounds.height);
    const edge_w = @min(edge_extent, bounds.width);
    const edge_h = @min(edge_extent, bounds.height);
    var corner_highlighted = false;
    for ([_]ResizeHandle{ .corner, .right, .bottom }) |handle| {
        const box: metrics.Rect = switch (handle) {
            .corner => .{
                .x = bounds.x + bounds.width - corner_w,
                .y = bounds.y + bounds.height - corner_h,
                .width = corner_w,
                .height = corner_h,
            },
            .right => .{
                .x = bounds.x + bounds.width - 1,
                .y = bounds.y,
                .width = edge_w,
                .height = @max(0, bounds.height - corner_h),
            },
            .bottom => .{
                .x = bounds.x,
                .y = bounds.y + bounds.height - 1,
                .width = @max(0, bounds.width - corner_w),
                .height = edge_h,
            },
        };
        if (box.width <= 0 or box.height <= 0) continue;
        const handle_key = (@as(u64, @backingInt(id)) << 2) | @backingInt(handle);
        const handle_id = try ctx.make_id(@src(), .{ .number = handle_key });
        const target: context.Target = .{ .id = handle_id, .box = box, .layer = priority };
        const axis: drag.Axis = switch (handle) {
            .corner => .both,
            .right => .horizontal,
            .bottom => .vertical,
        };
        const pointer: command.PointerShape = switch (handle) {
            .corner => .resize_nwse,
            .right => .resize_horizontal,
            .bottom => .resize_vertical,
        };
        const captured_before = ctx.capture == handle_id;
        _ = drag.source(ctx, src, target, .splitter, axis);
        const hovered = ctx.hovered(target);
        const active = ctx.capture == handle_id;
        if (hovered or active) {
            ctx.extras.pointer = pointer;
            if (handle == .corner) corner_highlighted = true;
        }
        if (ctx.drag.owner == handle_id) {
            if (!captured_before) {
                state.grab_size = Dialog.clamped_size(
                    m,
                    size_ptr.*,
                    options.inset,
                    options.min_size,
                    options.max_size,
                );
            }
            if (ctx.drag.phase == .moving or ctx.drag.phase == .released) {
                const dx = if (handle == .bottom) 0 else ctx.drag.position.x - ctx.drag.origin.x;
                const dy = if (handle == .right) 0 else ctx.drag.position.y - ctx.drag.origin.y;
                const raw: metrics.Size = .{
                    .width = state.grab_size.width + dx,
                    .height = state.grab_size.height + dy,
                };
                const next = Dialog.clamped_size(
                    m,
                    raw,
                    options.inset,
                    options.min_size,
                    options.max_size,
                );
                if (next.width != size_ptr.width or next.height != size_ptr.height) {
                    size_ptr.* = next;
                    ctx.refresh(src);
                }
            }
        }
    }
    return corner_highlighted;
}

fn draw_resize_grip(
    ctx: *Context,
    priority: layer.Layer,
    tag: []const u8,
    highlighted: bool,
) Error!void {
    const m = &ctx.metrics;
    const pixel = m.unit == .pixel;
    const extent: f32 = if (pixel) m.gap(.xl) else 1;
    const id = try ctx.make_id(@src(), .none);
    var decl = element.box_declaration(ctx, .{
        .tag = tag,
        .width = .{ .fixed = extent },
        .height = .{ .fixed = extent },
        .padding = if (pixel) .sm else .none,
        .align_x = .end,
        .align_y = .end,
    });
    decl.floating = .{
        .z_index = priority.z() + 1,
        .attach_to = .parent,
        .attach_points = .{ .element = .right_bottom, .parent = .right_bottom },
        .pointer_capture_mode = .passthrough,
    };
    try ctx.open(id, decl, .{
        .label = try ctx.add_text("Resize dialog"),
        .tag = try ctx.add_tag(id, tag),
    });
    defer ctx.close();
    const color: command.ColorToken = if (highlighted) .text else .muted;
    if (pixel) {
        const mark = m.gap(.md);
        _ = try element.box_begin(ctx, @src(), .{
            .width = .{ .fixed = mark },
            .height = .{ .fixed = mark },
            .border = .thin,
            .border_color = color,
            .border_sides = .{
                .left = false,
                .top = false,
                .right = true,
                .bottom = true,
            },
            .radius = .chip,
        });
        element.box_end(ctx);
    } else {
        _ = try element.label(ctx, @src(), "┘", .{ .color = color });
    }
}

const BODY_CLIP_SRC = body_clip_src();
const BODY_CONTENT_SRC = body_content_src();
const BODY_VBAR_SRC = body_vbar_src();

fn body_clip_src() SourceLocation {
    return @src();
}

fn body_content_src() SourceLocation {
    return @src();
}

fn body_vbar_src() SourceLocation {
    return @src();
}

fn dialog_body_max_height(
    ctx: *const Context,
    options: Options,
    footer_height: f32,
    gap_token: metrics.Space,
) f32 {
    const frame = ctx.metrics.size;
    const outer_margin: f32 = if (ctx.metrics.unit == .pixel)
        @floatFromInt(ctx.metrics.space(.xxl))
    else
        0;
    const clamped_win = @max(ctx.metrics.line, frame.height - 2 * outer_margin);
    var modal_max_h = @min(ctx.metrics.modal_max.height, clamped_win);
    if (options.max_size) |limit| modal_max_h = @min(modal_max_h, limit.height);
    const pad: f32 = @floatFromInt(ctx.metrics.space(options.padding));
    const border: f32 = @floatFromInt(ctx.metrics.border(.thin));
    const gap_px: f32 = @floatFromInt(ctx.metrics.space(gap_token));
    var chrome: f32 = 2 * (pad + border);
    if (options.title.len != 0) {
        chrome += ctx.text_size(.h3, options.title).height + gap_px;
    }
    if (footer_height > 0) chrome += footer_height + gap_px;
    return @max(ctx.metrics.line, modal_max_h - chrome);
}

fn open_dialog_body(
    ctx: *Context,
    src: SourceLocation,
    card: Id,
    state: *ModalState,
    max_height: f32,
    gap: metrics.Space,
) Error!Id {
    const clip_id = try ctx.make_id(BODY_CLIP_SRC, .none);
    const content_id = id_file.make(clip_id, BODY_CONTENT_SRC, .none);
    const bar_id = id_file.make(clip_id, BODY_VBAR_SRC, .none);
    const outer_box = ctx.box_of(clip_id);
    const inner_box = ctx.box_of(content_id);
    if (outer_box == null or inner_box == null) ctx.refresh(src);
    const view_height = if (outer_box) |box| box.height else 0;
    const content_height = if (inner_box) |box| box.height else 0;
    const limit: f32 = @max(0, content_height - view_height);
    var vbar: scroll.VerticalBar = .{
        .offset = state.scroll_y,
        .view_height = view_height,
        .content_height = content_height,
    };
    if (outer_box) |box| {
        if (scroll.VerticalBar.drag(&state.vbar_grab, ctx, bar_id, box, &vbar)) {
            state.scroll_y = vbar.offset;
            state.scroll_rem = 0;
        }
    }
    state.scroll_y = std.math.clamp(state.scroll_y, 0, limit);
    if (limit > 0.5) {
        if (ctx.target_of(clip_id)) |target| {
            for (ctx.frame_events()) |*event| {
                if (event.handled) continue;
                switch (event.data) {
                    .wheel => |wheel| {
                        if (ctx.match(event, target, @src()) != .yes) continue;
                        const down, _ = scroll.wheel_axes(wheel);
                        if (down == 0 or !std.math.isFinite(down)) continue;
                        if (ctx.wheel_claimed_by_child(event, clip_id, down, 0)) continue;
                        if (!scroll.wheel_offset(
                            ctx.metrics,
                            &state.scroll_y,
                            &state.scroll_rem,
                            down,
                            limit,
                        )) continue;
                        ctx.latch_wheel(clip_id, wheel.position);
                        ctx.handle(event, @src());
                    },
                    .key => |key_ev| {
                        if (ctx.focus != card or !key_ev.mods.is_none()) continue;
                        const step = ctx.metrics.line;
                        const next: f32 = switch (key_ev.code) {
                            .up => state.scroll_y - step,
                            .down => state.scroll_y + step,
                            .page_up => state.scroll_y - view_height,
                            .page_down => state.scroll_y + view_height,
                            .home => 0,
                            .end => limit,
                            else => continue,
                        };
                        state.scroll_y = std.math.clamp(next, 0, limit);
                        state.scroll_rem = 0;
                        ctx.handle(event, @src());
                    },
                    else => {},
                }
            }
        }
    } else {
        state.scroll_y = 0;
        state.scroll_rem = 0;
    }
    state.scroll_y = std.math.clamp(state.scroll_y, 0, limit);
    vbar.offset = state.scroll_y;

    var outer = element.box_declaration(ctx, .{
        .direction = .column,
        .width = .grow,
        .height = .fit,
        .height_max = max_height,
        .clip_y = true,
    });
    outer.clip.child_offset = .{ .x = 0, .y = -state.scroll_y };
    if (ctx.metrics.unit == .pixel and vbar.needs_scrollbar()) {
        outer.layout.padding.right +|= scroll.VerticalBar.gutter_px(ctx);
    }
    try ctx.open(clip_id, outer, .{});
    if (limit > 0.5) {
        ctx.record_scroll(.{
            .id = clip_id,
            .wheel_id = clip_id,
            .can_up = state.scroll_y > 0,
            .can_down = state.scroll_y < limit,
        });
        if (outer_box) |box| {
            const draw_id = try ctx.make_id(BODY_VBAR_SRC, .none);
            try scroll.VerticalBar.draw(ctx, draw_id, "dialog_vbar", box, vbar);
        }
    }
    try element.box_open(ctx, try ctx.make_id(BODY_CONTENT_SRC, .none), .{
        .direction = .column,
        .width = .grow,
        .height = .fit,
        .gap = gap,
    });
    return clip_id;
}

fn modal_end_body(ctx: *Context) void {
    const order = (ctx.store.find(
        ModalOrder,
        .{ .id = .none, .slot = 2 },
    ) catch null) orelse return;
    if (order.open_len == 0) return;
    const top = (ctx.store.find(OpenModal, .{
        .id = .none,
        .slot = OPEN_SLOT_BASE + order.open_len - 1,
    }) catch null) orelse return;
    if (!top.body_open) return;
    ctx.close();
    ctx.close();
    top.body_open = false;
}

fn modal_end(ctx: *Context) void {
    const order = (ctx.store.find(ModalOrder, .{ .id = .none, .slot = 2 }) catch null) orelse {
        ctx.layer_pop();
        return;
    };
    assert(order.open_len > 0);
    order.open_len -= 1;
    const top = (ctx.store.find(OpenModal, .{
        .id = .none,
        .slot = OPEN_SLOT_BASE + order.open_len,
    }) catch null) orelse {
        ctx.layer_pop();
        return;
    };
    const had_footer = top.body_scrolled and !top.body_open;
    if (top.body_open) {
        ctx.close();
        ctx.close();
        top.body_open = false;
    }
    if (had_footer) {
        if (ctx.store.find(ModalState, .{ .id = top.id, .slot = 0 }) catch null) |state| {
            if (ctx.box_of(top.card_id)) |card_box| {
                if (ctx.box_of(top.body_clip_id)) |clip_box| {
                    const card_bottom = card_box.y + card_box.height - top.body_pad;
                    const clip_bottom = clip_box.y + clip_box.height;
                    const next_footer = @max(0, card_bottom - clip_bottom);
                    if (@abs(next_footer - state.footer_height) > 0.5) {
                        state.footer_height = next_footer;
                        ctx.refresh(@src());
                    }
                }
            }
        }
    }
    const card_tree: elements.Tree = .{
        .outer = false,
        .closes = top.card_closes,
        .id = top.card_id,
        .trap = top.card_trap,
        .dismiss_outside = top.card_dismiss,
        .layer = top.card_layer,
        .src = @src(),
    };
    card_tree.end(ctx);
    for (0..top.holder_closes) |_| ctx.close();
    ctx.layer_pop();
    if (elements.dismiss_cause(ctx, top.card_id)) |cause| {
        const should_close = switch (cause) {
            .escape => top.close_on_escape,
            .outside_press => top.close_on_outside_press and !top.is_inset,
        };
        if (should_close) {
            if (ctx.store.find(ModalState, .{ .id = top.id, .slot = 0 }) catch null) |state| {
                state.pending_close = switch (cause) {
                    .escape => .escape,
                    .outside_press => .outside_press,
                };
                ctx.redo_frame(@src());
            }
        }
    }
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

fn inset_scrim_dismiss(
    ctx: *Context,
    src: SourceLocation,
    state: *ModalState,
    options: Options,
) ?CloseCause {
    const box = ctx.box_of(state.card) orelse return null;
    const events = ctx.frame_events();
    assert(events.len <= ctx.options.events_max);
    for (events) |*event| {
        if (event.handled) continue;
        const mouse = switch (event.data) {
            .mouse => |mouse| mouse,
            else => continue,
        };
        if (mouse.button != .left) continue;
        const outside = !box.contains(mouse.position) and
            !above_modal(ctx, state.priority, mouse.position);
        const armed = state.scrim_pressed;
        state.scrim_pressed = mouse.action == .press and outside;
        if (outside) ctx.handle(event, src);
        if (armed and outside and mouse.action == .release and
            options.close_on_outside_press) return .outside_press;
    }
    block_outside_focus(ctx, state, box);
    return null;
}

fn dismiss_without_escape(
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
                if (options.inset != null) continue;
                ctx.handle(event, src);
            },
            .mouse => |mouse| {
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
    block_outside_focus(ctx, state, box);
    return null;
}

fn block_outside_focus(ctx: *Context, state: *const ModalState, box: ?metrics.Rect) void {
    // A blocked scrim press must not clear the current dialog focus.
    assert(ctx.pointer_focus.items.len <= ctx.options.events_max);
    for (ctx.pointer_focus.items) |*focus| {
        if (above_modal(ctx, state.priority, focus.position)) continue;
        if (box) |bounds| {
            if (bounds.contains(focus.position)) continue;
        }
        focus.handled = true;
    }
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
