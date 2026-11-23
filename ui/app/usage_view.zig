//! The account view in the graphical status row.
const std = @import("std");
const ymui = @import("ymui");
const ProviderUsage = @import("ProviderUsage.zig");
const Context = ymui.Context;
pub const Error = ymui.Canvas.Error;
const SMALL: ymui.element.LabelOptions = .{ .role = .small, .color = .muted, .wrap = .none };

pub const Popover = struct {
    pinned: bool = false,
    suppress_hover: bool = false,
    card: ymui.Id = .none,

    pub fn dismiss(view: *Popover, usage: *ProviderUsage) void {
        view.* = .{ .suppress_hover = true };
        usage.shown = false;
    }

    pub fn keys(view: *Popover, usage: *ProviderUsage, ctx: *Context) void {
        if (!usage.shown) return;
        for (ctx.frame_events()) |*event| {
            if (event.handled or event.data != .key) continue;
            const key = event.data.key;
            if (key.action != .press or key.code != .escape) continue;
            ctx.handle(event, @src());
            view.dismiss(usage);
            ctx.refresh(@src());
            return;
        }
    }
};

pub fn width_of(usage: *const ProviderUsage, ctx: *Context) f32 {
    if (!usage.enabled) return 0;
    const gap: f32 = @floatFromInt(ctx.metrics.space(.row_gap));
    var width: f32 = 0;
    if (usage.snapshot) |*snapshot| {
        for (snapshot.rows()) |*row| {
            var buffer: [ProviderUsage.TEXT_BYTES_MAX]u8 = undefined;
            const line = usage.compact(row, &buffer);
            if (line.meter != null) {
                width += ctx.text_size(.small, line.label).width + meter_width(ctx) + 2 * gap;
            }
            width += ctx.text_size(.small, line.value).width + gap;
        }
    }
    return if (width == 0) ctx.text_size(.small, "Usage").width + gap else width;
}

pub fn draw(
    view: *Popover,
    usage: *ProviderUsage,
    ctx: *Context,
    interactive: bool,
    width_max: f32,
) Error!void {
    if (!usage.enabled) return;
    const pixels = ctx.metrics.unit == .pixel;
    if (!pixels) {
        try compact_rows(usage, ctx, false);
        return;
    }
    const id = try ctx.make_id(@src(), .none);
    const hit = try ymui.element.interact(ctx, @src(), id, .{ .disabled = !interactive });
    const hovering_card = if (ctx.target_of(view.card)) |card| ctx.hovered(card) else false;
    const hovering = ctx.support_hover and (hit.hovered or hovering_card);
    if (!hovering) view.suppress_hover = false;
    if (hit.fired()) {
        view.pinned = !view.pinned;
        view.suppress_hover = !view.pinned;
    }
    if (!interactive) view.dismiss(usage);
    const open = interactive and (view.pinned or (hovering and !view.suppress_hover));
    if (open != usage.shown) ctx.refresh(@src());
    usage.shown = open;
    try ymui.element.box_open(ctx, id, .{
        .tag = "provider_usage",
        .semantic = .button,
        .accessible_label = "Provider usage",
        .states = hit.states(open, false),
        .direction = .row,
        .height = .{ .fixed = ctx.metrics.line },
        .align_y = .center,
        .gap = .row_gap,
        .fill = if (hit.ring) .hover else .none,
    });
    defer ymui.box_end(ctx);
    if (width_of(usage, ctx) <= width_max) {
        try compact_rows(usage, ctx, true);
    } else {
        _ = try ymui.label(ctx, @src(), "Usage", SMALL);
    }
    view.card = if (open) try draw_card(usage, ctx) else .none;
}

fn compact_rows(usage: *const ProviderUsage, ctx: *Context, pixels: bool) Error!void {
    if (usage.snapshot) |*snapshot| {
        if (snapshot.count > 0) {
            for (snapshot.rows(), 0..) |*row, index| {
                var buffer: [ProviderUsage.TEXT_BYTES_MAX]u8 = undefined;
                const line = usage.compact(row, &buffer);
                var label = SMALL;
                label.key = .{ .number = index };
                label.color = if (pixels and snapshot.state == .fresh) .faint_text else .muted;
                if (line.meter) |meter| {
                    _ = try ymui.label(ctx, @src(), line.label, label);
                    try draw_meter(ctx, index, meter, snapshot.state == .stale);
                }
                _ = try ymui.label(ctx, @src(), line.value, label);
            }
            return;
        }
    }
    _ = try ymui.label(ctx, @src(), "Usage", SMALL);
}

fn meter_width(ctx: *Context) f32 {
    return if (ctx.metrics.unit == .pixel) 24 * ctx.metrics.line / 20 else 3 * ctx.metrics.line;
}

fn draw_meter(ctx: *Context, index: usize, meter: ProviderUsage.Meter, stale: bool) Error!void {
    const pixels = ctx.metrics.unit == .pixel;
    const width = meter_width(ctx);
    const height: f32 = @floatFromInt(@max(1, ctx.metrics.space(.sm)));
    const key: ymui.id.Key = .{ .number = index };
    _ = try ymui.row_begin(ctx, @src(), .{
        .key = key,
        .tag = if (pixels) "usage_meter" else "",
        .width = .{ .fixed = width },
        .height = .{ .fixed = height },
        .fill = .border,
        .radius = .round,
    });
    defer ymui.row_end(ctx);
    if (!pixels) {
        _ = try ymui.box_begin(ctx, @src(), .{
            .width = .{ .percent = meter.fraction },
            .height = .grow,
            .fill = .accent,
            .radius = .round,
        });
        ymui.box_end(ctx);
        return;
    }
    const canvas = try ymui.canvas_begin(ctx, @src(), .{
        .width = .{ .fixed = width },
        .height = .{ .fixed = height },
    });
    defer ymui.canvas_end(ctx);
    if (meter.fraction > 0) {
        const fill: ymui.command.ColorToken = if (stale) .muted else switch (meter.tone) {
            .quiet => .muted,
            .warning => .warning,
            .danger => .danger,
        };
        const used = @min(width, @max(height, width * meter.fraction));
        try canvas.draw_rect(.{ .width = used, .height = height }, .{
            .fill = fill,
            .radius = height / 2,
        });
    }
    if (meter.tick) |tick| {
        const tick_width = 1 / ctx.metrics.density;
        const x = std.math.clamp(width * tick - tick_width / 2, 0, width - tick_width);
        try canvas.draw_rect(.{ .x = x, .width = tick_width, .height = height }, .{
            .fill = .strong,
        });
    }
}

fn draw_card(usage: *const ProviderUsage, ctx: *Context) Error!ymui.Id {
    const id = try ymui.layer_begin(ctx, @src(), .{
        .placement = .above,
        .card = .{
            .tag = "provider_usage_popover",
            .direction = .column,
            .width = .{ .fixed = 275 * ctx.metrics.line / 20 },
            .gap = .xs,
            .padding = .md,
            .clip_x = true,
            .clip_y = true,
            .border = .thin,
            .border_color = .border,
            .radius = .card,
            .fill = .surface,
        },
    });
    defer ymui.layer_end(ctx);
    var buffer: [ProviderUsage.TEXT_BYTES_MAX]u8 = undefined;
    _ = try ymui.label(ctx, @src(), usage.title(&buffer), .{ .role = .bold });
    if (usage.age(&buffer)) |text| _ = try ymui.label(ctx, @src(), text, SMALL);
    if (usage.notice()) |text| _ = try ymui.label(ctx, @src(), text, SMALL);
    if (usage.snapshot) |*snapshot| {
        for (snapshot.rows(), 0..) |*row, index| {
            const key: ymui.id.Key = .{ .number = index };
            _ = try ymui.row_begin(ctx, @src(), .{ .key = key, .gap = .sm });
            _ = try ymui.label(ctx, @src(), ProviderUsage.row_title(row), .{ .role = .small });
            try ymui.spacer(ctx, @src(), .none);
            _ = try ymui.label(ctx, @src(), ProviderUsage.detail(row, &buffer), SMALL);
            ymui.row_end(ctx);
            try draw_timing(usage, ctx, row, index);
        }
    }
    return id;
}

fn draw_timing(
    usage: *const ProviderUsage,
    ctx: *Context,
    row: *const @import("ymir_client").provider_usage.Row,
    index: usize,
) Error!void {
    var buffer: [ProviderUsage.TEXT_BYTES_MAX]u8 = undefined;
    const reset = usage.reset(row, &buffer) orelse return;
    _ = try ymui.row_begin(ctx, @src(), .{ .key = .{ .number = index }, .gap = .sm });
    defer ymui.row_end(ctx);
    if (usage.pace(row)) |text| _ = try ymui.label(ctx, @src(), text, SMALL);
    _ = try ymui.label(ctx, @src(), reset, SMALL);
}
