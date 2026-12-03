//! Edge stacks of notices. The caller owns the queue and handles close results.
const std = @import("std");
const command = @import("command.zig");
const context = @import("context.zig");
const element = @import("element.zig");
const ids = @import("id.zig");
const layer = @import("layer.zig");
const metrics = @import("metrics.zig");
const toast_card = @import("kit/toast_card.zig");

const assert = std.debug.assert;
const Context = context.Context;
const Error = context.Error;
const SourceLocation = std.lang.SourceLocation;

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

/// The edge stacks of a queue of notices, chained: `ToastHost.new().placement(.top_right)`,
/// then `show(ctx, @src(), &toasts)` once per frame.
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

    /// Tag on each card. Controls use `toast_action` and `toast_close`.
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
};

const Options = struct {
    key: ids.Key = .none,
    /// Tag on each card. Controls use `toast_action` and `toast_close`.
    tag: []const u8 = "toast",
    disabled: bool = false,
    /// The host has no Tab stops.
    tab_index: u16 = 0,
    placement: Placement = .bottom_right,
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
            reasons[index] = try draw_card(ctx, entry, card.options, origin, options.disabled);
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

const StackCard = struct {
    options: element.BoxOptions,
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
        const width = card.options.width.fixed;
        const bottom = frame.size.height - inset - card.options.height.fixed;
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
        const placement = entry.placement orelse options.placement;
        const key = ids.make(host_id, @src(), .{ .number = @backingInt(entry.id) });
        const card = card_options(ctx, entry, .{ .number = @backingInt(key) }, options.tag);
        const offset = offsets.get(placement);
        const end = offset + card.height.fixed;
        offsets.set(placement, end + gap);
        if (card.width.fixed <= 0 or end > height_max) continue;
        layout.cards[index] = .{ .options = card, .placement = placement, .offset = offset };
        layout.heights.set(placement, end);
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

fn card_options(
    ctx: *const Context,
    entry: *const Entry,
    key: ids.Key,
    tag: []const u8,
) element.BoxOptions {
    const border: command.ColorToken = switch (entry.tone) {
        .info => .border_focus,
        .success => .success,
        .warning => .warning,
        .danger => .danger,
    };
    const cell = ctx.metrics.unit == .cell;
    var card: element.BoxOptions = if (cell) .{
        .key = key,
        .width = .{ .fixed = 40 },
        .height = .{ .fixed = 3 },
        .gap = .sm,
        .align_y = .center,
        .fill = .surface,
        .border = .thin,
        .border_color = border,
        .radius = .card,
    } else toast_card.pixels(ctx, key, border);
    const available = @max(0, ctx.metrics.size.width - 2 * edge_inset(ctx.metrics));
    card.width.fixed = @min(card.width.fixed, available);
    card.padding_x = if (cell) .sm else .xl;
    card.tag = tag;
    card.clip_x = true;
    card.clip_y = true;
    if (entry.title_len != 0) card.height.fixed += ctx.metrics.line;
    return card;
}

fn draw_card(
    ctx: *Context,
    entry: *Entry,
    card: element.BoxOptions,
    origin: metrics.Point,
    disabled: bool,
) Error!?CloseCause {
    const layout_id = try layer.Overlay.new()
        .layer(.toast)
        .origin(origin)
        .occlusion(.except_scroll)
        .card(card)
        .begin(ctx, @src());
    defer layer.Overlay.end(ctx);
    if (layout_id != entry.layout_id) ctx.refresh(@src());
    entry.layout_id = layout_id;
    if (ctx.target_of(layout_id)) |target| {
        // A press on a notice must not take focus from the page, even on its controls.
        assert(ctx.pointer_focus.items.len <= ctx.options.events_max);
        for (ctx.pointer_focus.items) |*focus| {
            if (ctx.match_point(focus.position, target) == .yes) focus.handled = true;
        }
    }
    try draw_message(ctx, entry);
    var cause: ?CloseCause = null;
    if (entry.action_len) |len| {
        if (try control(ctx, @src(), .{ .action = entry.action[0..len] }, disabled)) {
            cause = .action;
        }
    }
    if (try control(ctx, @src(), .close, disabled)) {
        if (cause == null) cause = .button;
    }
    return cause;
}

fn draw_message(ctx: *Context, entry: *const Entry) Error!void {
    _ = try element.box_begin(ctx, @src(), .{
        .width = .grow,
        .direction = .column,
        .clip_x = true,
    });
    defer element.box_end(ctx);
    if (entry.title_len != 0) {
        _ = try element.label(ctx, @src(), entry.title[0..entry.title_len], .{
            .role = .bold,
            .color = .strong,
            .wrap = .none,
        });
    }
    try toast_card.draw_message(ctx, entry.text[0..entry.text_len]);
}

const Control = union(enum) { close, action: []const u8 };

// The shared card's buttons take focus. Notice controls are pointer-only instead.
fn control(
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
    try element.box_open(ctx, id, .{
        .tag = if (kind == .close) "toast_close" else "toast_action",
        .semantic = .button,
        .accessible_label = label,
        .states = hit.states(false, disabled),
        .width = if (kind == .close) .{ .fixed = ctx.metrics.line } else .fit,
        .width_max = ctx.metrics.size.width / 3,
        .height = .grow,
        .align_x = .center,
        .align_y = .center,
        .clip_x = true,
    });
    defer element.box_end(ctx);
    _ = try element.label(ctx, @src(), if (kind == .close) icon.glyph() else label, .{
        .color = if (disabled) .faint else if (hit.hovered) .strong else switch (kind) {
            .close => .faint,
            .action => .accent,
        },
        .icon = icon,
        .wrap = .none,
    });
    return hit.clicked;
}
