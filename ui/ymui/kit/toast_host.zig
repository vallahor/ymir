//! Edge stacks of notices. Built on `ymui.elements`: supports both a self-contained queue
//! (`show`) with 8 edge placements (A7: 24 px from window edges, 16 px horizontal padding)
//! and a custom-card stack container (`begin`/`end`) used by the app.
const std = @import("std");
const command = @import("../command.zig");
const context = @import("../context.zig");
const element = @import("../element.zig");
const elements = @import("../elements.zig");
const ids = @import("../id.zig");
const metrics = @import("../metrics.zig");
const toast_card = @import("toast_card.zig");

const assert = std.debug.assert;
const Context = context.Context;
const Error = context.Error;
const SourceLocation = std.lang.SourceLocation;
const div = elements.div;

pub const TOASTS_MAX = 4;
pub const TEXT_BYTES_MAX = 512;
pub const TITLE_BYTES_MAX = 128;
pub const ACTION_BYTES_MAX = 32;

pub const ToastId = enum(u32) { _ };
pub const Tone = enum(u8) { info, success, warning, danger };
pub const Placement = enum(u8) {
    top_left,
    top_right,
    bottom_left,
    bottom_right,
    top_center,
    bottom_center,
    left_center,
    right_center,
};

pub const Notice = struct {
    text: []const u8,
    title: []const u8 = "",
    tone: Tone = .info,
    action: ?[]const u8 = null,
    /// Null keeps the notice until the user closes it. Time starts on the first host frame.
    ms: ?u32 = 4000,
    /// Null uses the host placement. Each placement has its own stack.
    placement: ?Placement = null,
};

/// Result of opening a custom-card notice stack with `ToastHost.begin`.
pub const Stack = struct {
    id: ids.Id,
    /// True when the pointer hovers the stack box from the previous layout.
    held: bool,
};

/// The edge stacks of notices, chained: `ToastHost.new().placement(.top_right)`,
/// then `show(ctx, @src(), &toasts)` or `begin(ctx, @src())` / `ToastHost.end(ctx)`.
pub const ToastHost = struct {
    options: Options = .{},

    pub fn new() ToastHost {
        return .{};
    }

    pub fn key(host: ToastHost, value: ids.Key) ToastHost {
        var next = host;
        next.options.key = value;
        return next;
    }

    /// Tag on each card (for `show`) or on the stack container (for `begin`).
    pub fn tag(host: ToastHost, value: []const u8) ToastHost {
        var next = host;
        next.options.tag = value;
        return next;
    }

    pub fn disabled(host: ToastHost, value: bool) ToastHost {
        var next = host;
        next.options.disabled = value;
        return next;
    }

    /// Where a notice goes when it does not name its own placement.
    pub fn placement(host: ToastHost, value: Placement) ToastHost {
        var next = host;
        next.options.placement = value;
        return next;
    }

    /// Stack edge padding for `begin`/`end`. Null uses `.xxl` in pixels and `.sm` in cells.
    pub fn padding(host: ToastHost, value: metrics.Space) ToastHost {
        var next = host;
        next.options.padding = value;
        return next;
    }

    /// Declare after menus and modals so those layers get the first chance to handle Escape.
    /// Each stack starts with its newest card. Older cards that do not fit still time out.
    pub fn show(
        host: ToastHost,
        ctx: *Context,
        src: SourceLocation,
        toasts: *Toasts,
    ) Error!Result {
        return draw_host(ctx, src, toasts, host.options);
    }

    /// Open a custom-card stack on `Layer.toast` with `.except_scroll` occlusion.
    /// Pair with `ToastHost.end(ctx)`.
    pub fn begin(host: ToastHost, ctx: *Context, src: SourceLocation) Error!Stack {
        const frame = ctx.metrics.size;
        const pad = host.options.padding orelse
            if (ctx.metrics.unit == .pixel) metrics.Space.xxl else metrics.Space.sm;
        const outer_id = try ctx.make_id(src, .{ .text = "toast_host_frame" });
        const stack_id = try ctx.make_id(src, host.options.key);
        var tree = elements.open(ctx);
        defer tree.close();
        var outer = div()
            .with_id(outer_id)
            .anchored()
            .left(0)
            .top(0)
            .layer(.toast)
            .pointer_passthrough()
            .w(.{ .fixed = frame.width })
            .h(.{ .fixed = frame.height });
        outer = align_frame(outer, host.options.placement);
        var outer_tree = try tree.begin(ctx, outer);
        errdefer outer_tree.end(ctx);
        const stack_tree = try outer_tree.begin(ctx, div()
            .with_id(stack_id)
            .flex_col()
            .tag(host.options.tag)
            .p(pad)
            .gap(.md));
        errdefer stack_tree.end(ctx);
        try ctx.layer_push(.toast, stack_id, 2, false, .except_scroll);
        const held = if (ctx.box_of(stack_id)) |box|
            ctx.hovered(.{ .id = stack_id, .box = box, .layer = .toast })
        else
            false;
        return .{ .id = stack_id, .held = held };
    }

    /// Close a stack opened by `begin`.
    pub fn end(ctx: *Context) void {
        ctx.layer_pop();
    }
};

fn align_frame(box: elements.Element, place: Placement) elements.Element {
    var out = box;
    switch (place) {
        .top_left, .bottom_left, .left_center => out = out.justify_start(),
        .top_right, .bottom_right, .right_center => out = out.justify_end(),
        .top_center, .bottom_center => out = out.justify_center(),
    }
    switch (place) {
        .top_left, .top_center, .top_right => out = out.items_start(),
        .bottom_left, .bottom_center, .bottom_right => out = out.items_end(),
        .left_center, .right_center => out = out.items_center(),
    }
    return out;
}

const Options = struct {
    key: ids.Key = .none,
    /// Tag on each card. Controls use `toast_action` and `toast_close`.
    tag: []const u8 = "toast",
    disabled: bool = false,
    /// The host has no Tab stops.
    tab_index: u16 = 0,
    placement: Placement = .bottom_right,
    padding: ?metrics.Space = null,
};

pub const CloseCause = enum(u8) { timeout, escape, button, action };
pub const Closed = struct { id: ToastId, cause: CloseCause };
pub const Result = struct {
    entries: [TOASTS_MAX]Closed = undefined,
    count: u8 = 0,

    /// Closures from this frame, oldest first. Use the id to dispatch an action.
    pub fn closed(result: *const Result) []const Closed {
        return result.entries[0..result.count];
    }
};

const Entry = struct {
    id: ToastId,
    tone: Tone,
    remaining_ms: ?u32,
    placement: ?Placement,
    text: [TEXT_BYTES_MAX]u8 = undefined,
    title: [TITLE_BYTES_MAX]u8 = undefined,
    action: [ACTION_BYTES_MAX]u8 = undefined,
    text_len: u16,
    title_len: u8,
    action_len: ?u8,
    layout_id: ids.Id = .none,
    observed_ms: ?u64 = null,
    held: bool = false,
};

pub const PushError = error{ ToastsFull, TextTooLong, ToastIdsExhausted };

pub const Toasts = struct {
    entries: [TOASTS_MAX]Entry = undefined,
    count: u8 = 0,
    next_id: u32 = 1,

    /// Copy the notice's text. A full queue rejects the new notice without dropping any.
    pub fn push(toasts: *Toasts, notice: Notice) PushError!ToastId {
        assert(toasts.count <= TOASTS_MAX);
        if (toasts.count == TOASTS_MAX) return error.ToastsFull;
        if (toasts.next_id == 0) return error.ToastIdsExhausted;
        const action = notice.action orelse "";
        if (notice.text.len > TEXT_BYTES_MAX or notice.title.len > TITLE_BYTES_MAX or
            action.len > ACTION_BYTES_MAX) return error.TextTooLong;
        const id: ToastId = @fromBackingInt(toasts.next_id);
        var entry: Entry = .{
            .id = id,
            .tone = notice.tone,
            .remaining_ms = notice.ms,
            .placement = notice.placement,
            .text_len = @intCast(notice.text.len),
            .title_len = @intCast(notice.title.len),
            .action_len = if (notice.action != null) @intCast(action.len) else null,
        };
        @memcpy(entry.text[0..notice.text.len], notice.text);
        @memcpy(entry.title[0..notice.title.len], notice.title);
        @memcpy(entry.action[0..action.len], action);
        toasts.entries[toasts.count] = entry;
        toasts.count += 1;
        toasts.next_id +%= 1;
        return id;
    }

    pub fn len(toasts: *const Toasts) u8 {
        return toasts.count;
    }
};

fn draw_host(
    ctx: *Context,
    src: SourceLocation,
    toasts: *Toasts,
    options: Options,
) Error!Result {
    assert(toasts.count <= TOASTS_MAX);
    if (toasts.count == 0) return .{};
    const host_id = try ctx.make_id(src, options.key);
    var reasons: [TOASTS_MAX]?CloseCause = @splat(null);
    const entries = toasts.entries[0..toasts.count];
    var newest: ?usize = null;
    for (entries, 0..) |*entry, index| {
        if (tick(ctx, entry, options.disabled)) {
            reasons[index] = .timeout;
        } else {
            newest = index;
        }
    }
    if (!options.disabled) {
        if (newest) |index| {
            if (take_escape(ctx, src)) reasons[index] = .escape;
        }
    }

    const layout = measure_stacks(ctx, host_id, entries, &reasons, options);
    for (0..entries.len) |reverse_index| {
        const index = entries.len - 1 - reverse_index;
        const entry = &entries[index];
        if (reasons[index] != null) continue;
        if (layout.cards[index]) |card| {
            const origin = layout.origin(ctx.metrics, card);
            reasons[index] = try draw_card(ctx, entry, card.spec, origin, options.disabled);
        } else if (entry.layout_id != .none) {
            entry.layout_id = .none;
            ctx.refresh(src);
        }
    }

    var result: Result = .{};
    var kept: u8 = 0;
    for (entries, reasons[0..entries.len]) |entry, reason| {
        if (reason) |cause| {
            result.entries[result.count] = .{ .id = entry.id, .cause = cause };
            result.count += 1;
        } else {
            toasts.entries[kept] = entry;
            kept += 1;
            if (!entry.held) {
                if (entry.remaining_ms) |ms| ctx.wake_at(ctx.now_ms +| ms, src);
            }
        }
    }
    toasts.count = kept;
    if (result.count != 0) ctx.refresh(src);
    return result;
}

const CardSpec = struct {
    key: ids.Key,
    tag: []const u8,
    width: f32,
    height: f32,
    border: command.ColorToken,
};

const StackCard = struct {
    spec: CardSpec,
    placement: Placement,
    offset: f32,
};

fn edge_inset(frame: metrics.Metrics) f32 {
    // In cells .xl and .xxl have the same size; use the next larger step.
    return frame.gap(if (frame.unit == .cell) .xxxl else .xxl);
}

const StackSpans = std.EnumArray(Placement, f32);
const StackLayout = struct {
    cards: [TOASTS_MAX]?StackCard = @splat(null),
    heights: StackSpans = .initFill(0),

    fn origin(layout: *const StackLayout, frame: metrics.Metrics, card: StackCard) metrics.Point {
        const inset = edge_inset(frame);
        const width = card.spec.width;
        const bottom = frame.size.height - inset - card.spec.height;
        const middle = (frame.size.height - layout.heights.get(card.placement)) / 2;
        return .{
            .x = switch (card.placement) {
                .top_left, .bottom_left, .left_center => inset,
                .top_right, .bottom_right, .right_center => frame.size.width - inset - width,
                .top_center, .bottom_center => (frame.size.width - width) / 2,
            },
            .y = switch (card.placement) {
                .top_left, .top_center, .top_right => inset + card.offset,
                .bottom_left, .bottom_center, .bottom_right => bottom - card.offset,
                .left_center, .right_center => middle + card.offset,
            },
        };
    }
};

fn measure_stacks(
    ctx: *const Context,
    host_id: ids.Id,
    entries: []const Entry,
    reasons: *const [TOASTS_MAX]?CloseCause,
    options: Options,
) StackLayout {
    assert(entries.len <= TOASTS_MAX);
    const gap = ctx.metrics.gap(.md);
    const height_max = ctx.metrics.size.height - 2 * edge_inset(ctx.metrics);
    var layout: StackLayout = .{};
    var offsets: StackSpans = .initFill(0);
    // Measure each anchor separately so a side stack can center all its visible cards.
    for (0..entries.len) |reverse_index| {
        const index = entries.len - 1 - reverse_index;
        if (reasons[index] != null) continue;
        const entry = &entries[index];
        const place = entry.placement orelse options.placement;
        const key = ids.make(host_id, @src(), .{ .number = @backingInt(entry.id) });
        const spec = card_spec(ctx, entry, .{ .number = @backingInt(key) }, options.tag);
        const offset = offsets.get(place);
        const end = offset + spec.height;
        offsets.set(place, end + gap);
        if (spec.width <= 0 or end > height_max) continue;
        layout.cards[index] = .{ .spec = spec, .placement = place, .offset = offset };
        layout.heights.set(place, end);
    }
    return layout;
}

fn tick(ctx: *const Context, entry: *Entry, disabled: bool) bool {
    const remaining = entry.remaining_ms orelse return false;
    if (!entry.held) {
        const elapsed = ctx.now_ms -| (entry.observed_ms orelse ctx.now_ms);
        entry.remaining_ms = remaining -| @as(u32, @intCast(@min(remaining, elapsed)));
    }
    entry.observed_ms = ctx.now_ms;
    entry.held = false;
    if (!disabled and ctx.support_hover and ctx.window_focused) {
        if (ctx.box_of(entry.layout_id)) |box| {
            entry.held = ctx.match_point(ctx.pointer, .{
                .id = entry.layout_id,
                .box = box,
                .layer = .toast,
            }) == .yes;
        }
    }
    return !entry.held and entry.remaining_ms.? == 0;
}

fn take_escape(ctx: *Context, src: SourceLocation) bool {
    assert(ctx.layer_ids.items.len <= ctx.options.layers_max);
    for (ctx.layer_ids.items) |item| {
        if (item.layer == .menu or item.layer == .modal) return false;
    }
    const events = ctx.frame_events();
    assert(events.len <= ctx.options.events_max);
    for (events) |*event| {
        if (event.handled) continue;
        const key = switch (event.data) {
            .key => |key| key,
            else => continue,
        };
        if (key.code != .escape or key.action != .press or !key.mods.is_none()) continue;
        ctx.handle(event, src);
        return true;
    }
    return false;
}

fn card_spec(
    ctx: *const Context,
    entry: *const Entry,
    key: ids.Key,
    tag: []const u8,
) CardSpec {
    const border: command.ColorToken = switch (entry.tone) {
        .info => .border_focus,
        .success => .success,
        .warning => .warning,
        .danger => .danger,
    };
    const cell = ctx.metrics.unit == .cell;
    const base_w: f32 = if (cell) 40 else toast_card.width(ctx);
    const base_h: f32 = if (cell) 3 else toast_card.height(ctx);
    const available = @max(0, ctx.metrics.size.width - 2 * edge_inset(ctx.metrics));
    return .{
        .key = key,
        .tag = tag,
        .width = @min(base_w, available),
        .height = base_h + if (entry.title_len != 0) ctx.metrics.line else 0,
        .border = border,
    };
}

fn draw_card(
    ctx: *Context,
    entry: *Entry,
    spec: CardSpec,
    origin: metrics.Point,
    disabled: bool,
) Error!?CloseCause {
    const cell = ctx.metrics.unit == .cell;
    const layout_id = try ctx.make_id(@src(), spec.key);
    const theme = &ctx.options.theme;
    const override = if (!cell and spec.border == .success) theme.notice_success_border else null;

    var tree = elements.open(ctx);
    defer tree.close();
    var card = div()
        .with_id(layout_id)
        .tag(spec.tag)
        .anchored()
        .left(origin.x)
        .top(origin.y)
        .layer(.toast)
        .pointer_passthrough()
        .w(.{ .fixed = spec.width })
        .h(.{ .fixed = spec.height })
        .px(if (cell) .sm else .xl)
        .gap(if (cell) .sm else .lg)
        .items_center()
        .bg(.surface)
        .border(.thin)
        .border_color(spec.border)
        .rounded(.card)
        .overflow_hidden();
    if (!cell) {
        card = card.border_rgba(override).overlay_border().popup_shadow();
    }
    var card_tree = try tree.begin(ctx, card);
    ctx.layer_push(.toast, layout_id, 1, false, .except_scroll) catch |err| {
        card_tree.end(ctx);
        return err;
    };
    defer ctx.layer_pop();

    if (layout_id != entry.layout_id) ctx.refresh(@src());
    entry.layout_id = layout_id;
    if (ctx.target_of(layout_id)) |target| {
        // A press on a notice must not take focus from the page, even on its controls.
        assert(ctx.pointer_focus.items.len <= ctx.options.events_max);
        for (ctx.pointer_focus.items) |*focus| {
            if (ctx.match_point(focus.position, target) == .yes) focus.handled = true;
        }
    }

    var msg_col = div().w(.grow).flex_col().overflow_x_hidden();
    if (entry.title_len != 0) {
        msg_col = msg_col.child(elements.text(entry.title[0..entry.title_len])
            .text_role(.bold)
            .text_color(.strong)
            .whitespace_nowrap());
    }
    msg_col = msg_col.child(toast_card.message(entry.text[0..entry.text_len]));
    try card_tree.lower(ctx, msg_col);

    var cause: ?CloseCause = null;
    if (entry.action_len) |len| {
        const action: Control = .{ .action = entry.action[0..len] };
        if (try draw_control(&card_tree, ctx, @src(), action, disabled)) {
            cause = .action;
        }
    }
    if (try draw_control(&card_tree, ctx, @src(), .close, disabled)) {
        if (cause == null) cause = .button;
    }
    return cause;
}

const Control = union(enum) { close, action: []const u8 };

// The shared card's buttons take focus. Notice controls are pointer-only instead.
fn draw_control(
    tree: *elements.Tree,
    ctx: *Context,
    src: SourceLocation,
    kind: Control,
    disabled: bool,
) Error!bool {
    const id = try ctx.make_id(src, .none);
    const hit = try element.interact(ctx, src, id, .{ .tab = null, .disabled = disabled });
    const label = switch (kind) {
        .close => "Close",
        .action => |text| text,
    };
    const icon: command.Icon = if (kind == .close) .close else .none;
    const color: command.ColorToken = if (disabled)
        .faint
    else if (hit.hovered)
        .strong
    else switch (kind) {
        .close => .faint,
        .action => .accent,
    };
    const btn = div()
        .with_id(id)
        .hit(hit)
        .tag(if (kind == .close) "toast_close" else "toast_action")
        .semantic(.button)
        .accessible_label(label)
        .disabled(disabled)
        .w(if (kind == .close) .{ .fixed = ctx.metrics.line } else .fit)
        .max_w(ctx.metrics.size.width / 3)
        .h(.grow)
        .justify_center()
        .items_center()
        .overflow_x_hidden()
        .child(elements.text(if (kind == .close) icon.glyph() else label)
        .text_color(color)
        .icon(icon)
        .whitespace_nowrap());
    try tree.lower(ctx, btn);
    return hit.clicked;
}
