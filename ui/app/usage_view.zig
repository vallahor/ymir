//! The account view in the graphical status row.
const std = @import("std");
const ymui = @import("ymui");
const ProviderUsage = @import("ProviderUsage.zig");
const Context = ymui.Context;
pub const Error = ymui.Canvas.Error;
const CARD_LAYER = .menu;
const SMALL: ymui.element.LabelOptions = .{ .role = .small, .color = .muted, .wrap = .none };
const FAINT: ymui.element.LabelOptions = .{ .role = .small, .color = .faint_text, .wrap = .none };
const Row = @import("ymir_client").provider_usage.Row;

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

/// Without windows the usage part draws nothing; the ChatGPT website link stays.
fn visible(usage: *const ProviderUsage) bool {
    if (!usage.available()) return false;
    if (usage.website() != null) return true;
    const snapshot = usage.snapshot orelse return false;
    return snapshot.count != 0;
}

pub fn width_of(usage: *const ProviderUsage, ctx: *Context) f32 {
    if (!visible(usage)) return 0;
    const gap: f32 = @floatFromInt(ctx.metrics.space(.row_gap));
    if (usage.website() != null) {
        return ctx.text_size(.small, ProviderUsage.WEBSITE_LABEL).width + gap;
    }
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
    return width;
}

pub fn draw(
    view: *Popover,
    usage: *ProviderUsage,
    ctx: *Context,
    interactive: bool,
    width_max: f32,
    row: ymui.Id,
) Error!void {
    if (!usage.shown and view.card != .none) view.dismiss(usage);
    if (!visible(usage)) return;
    const pixels = ctx.metrics.unit == .pixel;
    if (!pixels) {
        try compact_rows(usage, ctx, false);
        return;
    }
    const id = try ctx.make_id(@src(), .none);
    const hit = try ymui.element.interact(ctx, @src(), id, .{ .disabled = !interactive });
    const hovering_card = hovering: {
        var card = ctx.target_of(view.card) orelse break :hovering false;
        if (usage.website() == null) break :hovering ctx.hovered(card);
        // Keep the card under the pointer while its link captures a press. Route in
        // the card's layer so its own occluder does not close the card before the click.
        card.layer = CARD_LAYER;
        break :hovering ctx.match_point(ctx.pointer, card) == .yes;
    };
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
    const chip = ctx.box_of(id);
    const area = ctx.box_of(row) orelse chip;
    view.card = if (open and chip != null)
        try draw_usage_popup(usage, ctx, chip.?, area.?)
    else
        .none;
    if (open and chip == null) ctx.refresh(@src());
}

fn compact_rows(usage: *const ProviderUsage, ctx: *Context, pixels: bool) Error!void {
    if (usage.website() != null) {
        _ = try ymui.label(ctx, @src(), ProviderUsage.WEBSITE_LABEL, SMALL);
        return;
    }
    if (usage.snapshot) |*snapshot| {
        if (snapshot.count > 0) {
            for (snapshot.rows(), 0..) |*row, index| {
                var buffer: [ProviderUsage.TEXT_BYTES_MAX]u8 = undefined;
                const line = usage.compact(row, &buffer);
                var label = SMALL;
                label.key = .{ .number = index };
                const fresh = pixels and snapshot.state == .fresh;
                label.color = if (fresh) .faint_text else .muted;
                if (index > 0) _ = try ymui.label(ctx, @src(), "·", label);
                var value = label;
                if (line.meter) |meter| {
                    _ = try ymui.label(ctx, @src(), line.label, label);
                    try draw_meter(ctx, index, meter, snapshot.state == .stale);
                    if (fresh) value.color = tone_color(meter.tone, .muted);
                }
                _ = try ymui.label(ctx, @src(), line.value, value);
            }
            return;
        }
    }
}

/// Dim under 70 %, warning under 90 %, danger above; `quiet` is the color under 70 %.
fn tone_color(tone: ProviderUsage.Tone, quiet: ymui.command.ColorToken) ymui.command.ColorToken {
    return switch (tone) {
        .quiet => quiet,
        .warning => .warning,
        .danger => .danger,
    };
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
        const tick_width = 1 / @max(1, ctx.metrics.density);
        const x = std.math.clamp(width * tick - tick_width / 2, 0, width - tick_width);
        try canvas.draw_rect(.{ .x = x, .width = tick_width, .height = height }, .{
            .fill = .strong,
        });
    }
}

const POPUP_WIDTH = 280;

/// The usage popover above its chip, its x kept in the status row: the head (the provider's
/// usage and its age), then per window its name and what is used, a bar with a tick where an
/// even spend would be, the pace and the reset. The ChatGPT website: its note and its link.
fn draw_usage_popup(
    usage: *ProviderUsage,
    ctx: *Context,
    chip: ymui.metrics.Rect,
    row: ymui.metrics.Rect,
) Error!ymui.Id {
    const scale = ctx.metrics.line / 20;
    const gap = 6 * scale;
    const pad = 12 * scale;
    const row_height = ctx.label_size(.{}, "").height + 2 * scale;
    const small_height = ctx.label_size(.{ .role = .small }, "").height + 2 * scale;
    const bar_height = 12 * scale;
    const website = usage.website() != null;
    const rows: []const Row = if (usage.snapshot) |*snapshot| snapshot.rows() else &.{};
    var width = POPUP_WIDTH * scale;
    var height = 2 * pad + small_height + 6 * scale;
    if (website) {
        const note_width = ctx.text_size(.small, ProviderUsage.WEBSITE_NOTE).width;
        width = @max(width, note_width + 2 * pad + scale);
        height = 2 * pad + 3 * small_height + 10 * scale;
    } else for (rows, 0..) |*item, index| {
        if (index > 0) height += 10 * scale;
        height += switch (item.data) {
            .balance => row_height,
            .quota => row_height + bar_height + small_height,
        };
    }
    // A stale reply is a failed read: the note under the meters says so.
    const failed_note = if (website) null else usage.notice();
    if (failed_note != null) height += small_height + 4 * scale;
    const x = std.math.clamp(chip.x - pad, row.x, @max(row.x + row.width - width, row.x));
    const id = try ymui.Overlay.new()
        .layer(CARD_LAYER)
        .origin(.{ .x = x, .y = chip.y - gap - height })
        .card(.{
            .tag = "provider_usage_popover",
            .direction = .column,
            .width = .{ .fixed = width },
            .height = .{ .fixed = height },
            .padding = .md,
            .clip_x = true,
            .clip_y = true,
            .border = .thin,
            .border_color = .border_focus,
            .overlay_border = true,
            .radius = .card,
            .fill = .surface,
        })
        .begin(ctx, @src());
    defer ymui.Overlay.end(ctx);
    var buffer: [ProviderUsage.TEXT_BYTES_MAX]u8 = undefined;
    _ = try ymui.row_begin(ctx, @src(), .{
        .width = .grow,
        .height = .{ .fixed = small_height },
        .align_y = .center,
    });
    if (website) {
        if (try draw_website_link(ctx, @src(), usage.title(&buffer), .small)) {
            usage.open_website = true;
        }
    } else {
        _ = try ymui.label(ctx, @src(), usage.title(&buffer), FAINT);
        try ymui.spacer(ctx, @src(), .none);
        if (usage.age(&buffer)) |text| _ = try ymui.label(ctx, @src(), text, FAINT);
    }
    ymui.row_end(ctx);
    try space(ctx, @src(), 0, 6 * scale);
    if (website) {
        var note = SMALL;
        note.color = .muted;
        _ = try ymui.label(ctx, @src(), ProviderUsage.WEBSITE_NOTE, note);
        try space(ctx, @src(), 0, 4 * scale);
        if (try draw_website_link(ctx, @src(), ProviderUsage.WEBSITE_LABEL, .bold)) {
            usage.open_website = true;
        }
        return id;
    }
    const stale = if (usage.snapshot) |snapshot| snapshot.state != .fresh else true;
    for (rows, 0..) |*item, index| {
        if (index > 0) try space(ctx, @src(), index, 10 * scale);
        const key: ymui.id.Key = .{ .number = index };
        var line: [ProviderUsage.TEXT_BYTES_MAX]u8 = undefined;
        var color: ymui.command.ColorToken = .text;
        var compact: ?ProviderUsage.Meter = null;
        if (item.data == .quota) {
            compact = usage.compact(item, &line).meter;
            color = tone_color(compact.?.tone, .text);
        }
        if (stale) color = .muted;
        _ = try ymui.row_begin(ctx, @src(), .{
            .key = key,
            .width = .grow,
            .height = .{ .fixed = row_height },
            .align_y = .center,
        });
        _ = try ymui.label(ctx, @src(), ProviderUsage.row_title(item), .{
            .key = key,
            .color = .muted,
            .wrap = .none,
        });
        try ymui.spacer(ctx, @src(), .none);
        _ = try ymui.label(ctx, @src(), ProviderUsage.detail(item, &buffer), .{
            .key = key,
            .color = color,
            .wrap = .none,
        });
        ymui.row_end(ctx);
        const meter = compact orelse continue;
        try draw_bar(ctx, index, meter, color, .{ .width = width - 2 * pad, .height = bar_height });
        try draw_timing(usage, ctx, item, index, small_height);
    }
    if (failed_note) |text| {
        try space(ctx, @src(), 0, 4 * scale);
        _ = try ymui.label(ctx, @src(), text, FAINT);
    }
    return id;
}

/// A fixed gap in the popover's column.
fn space(ctx: *Context, src: std.builtin.SourceLocation, index: usize, height: f32) Error!void {
    _ = try ymui.box_begin(ctx, src, .{
        .key = .{ .number = index },
        .height = .{ .fixed = height },
    });
    ymui.box_end(ctx);
}

/// The popover's bar: a 6 px track, what is used, and a tick at the time gone.
fn draw_bar(
    ctx: *Context,
    index: usize,
    meter: ProviderUsage.Meter,
    color: ymui.command.ColorToken,
    size: ymui.metrics.Size,
) Error!void {
    const scale = ctx.metrics.line / 20;
    const canvas = try ymui.canvas_begin(ctx, @src(), .{
        .key = .{ .number = index },
        .width = .{ .fixed = size.width },
        .height = .{ .fixed = size.height },
    });
    defer ymui.canvas_end(ctx);
    const track_height = 6 * scale;
    const track: ymui.metrics.Rect = .{
        .y = (size.height - track_height) / 2,
        .width = size.width,
        .height = track_height,
    };
    try canvas.draw_rect(track, .{ .fill = .border, .radius = 3 * scale });
    if (meter.fraction > 0) {
        var used = track;
        used.width = @min(track.width, @max(track.height, track.width * meter.fraction));
        try canvas.draw_rect(used, .{ .fill = color, .radius = 3 * scale });
    }
    const tick = meter.tick orelse return;
    const x = track.width * tick;
    try canvas.draw_rect(.{
        .x = x - 3 * scale,
        .width = 6 * scale,
        .height = size.height,
    }, .{ .fill = .surface });
    try canvas.draw_rect(.{
        .x = x - scale,
        .width = 2 * scale,
        .height = size.height,
    }, .{ .fill = .strong, .radius = scale });
}

fn draw_website_link(
    ctx: *Context,
    src: std.builtin.SourceLocation,
    title: []const u8,
    role: @FieldType(ymui.element.LabelOptions, "role"),
) Error!bool {
    const id = try ctx.make_id(src, .none);
    const hit = try ymui.element.interact(ctx, src, id, .{});
    try ymui.element.box_open(ctx, id, .{
        .semantic = .link,
        .accessible_label = title,
        .states = hit.states(false, false),
        .fill = if (hit.ring or hit.hovered) .hover else .none,
    });
    defer ymui.box_end(ctx);
    _ = try ymui.label(ctx, src, title, .{ .role = role, .color = .accent });
    return hit.fired();
}

fn draw_timing(
    usage: *const ProviderUsage,
    ctx: *Context,
    row: *const Row,
    index: usize,
    height: f32,
) Error!void {
    var buffer: [ProviderUsage.TEXT_BYTES_MAX]u8 = undefined;
    _ = try ymui.row_begin(ctx, @src(), .{
        .key = .{ .number = index },
        .width = .grow,
        .height = .{ .fixed = height },
        .align_y = .center,
    });
    defer ymui.row_end(ctx);
    if (usage.pace_of_row(row)) |pace| {
        var label = SMALL;
        label.color = switch (pace) {
            .ahead => .warning,
            .on_pace => .faint_text,
            .under => .diff_add,
        };
        _ = try ymui.label(ctx, @src(), ProviderUsage.pace_text(pace), label);
    }
    try ymui.spacer(ctx, @src(), .none);
    if (usage.reset(row, &buffer)) |text| _ = try ymui.label(ctx, @src(), text, FAINT);
}
