//! The status bar customizer: a card above the status row with one line for each item and its
//! four zones. A right click on the row opens it. The settings draw the same lines in their page.
const std = @import("std");
const titan = @import("titan");
const zones = @import("status_zones.zig");
const StatusCustomizer = @This();

const elements = titan.elements;
const div = elements.div;
const Context = titan.Context;
const Error = titan.context.Error;
const StatusItem = zones.StatusItem;
const StatusZone = zones.StatusZone;
const ZoneLayout = zones.ZoneLayout;

/// The card's width and its space to the row and to the window top, at the 20 px line.
const CARD_PX: f32 = 440;
const EDGE_PX: f32 = 8;
const TAG_BYTES_MAX = 64;
const ZONES_NOTE = "Click a zone to move an item";
const LOCKED_NOTE = "Custom format: zones drop parts of it";

open: bool = false,
/// The status row drew in this frame. A page tab or another view hides the row and its card.
drawn: bool = false,
/// The card of the last frame: a press in it does not close it.
card: titan.Id = .none,
/// The layout that the user chose; the app takes it and stores its template.
chosen: ?ZoneLayout = null,

pub fn take(customizer: *StatusCustomizer) ?ZoneLayout {
    defer customizer.chosen = null;
    return customizer.chosen;
}

/// Starts the frame. Escape closes the card before another part of the window reads the key.
pub fn keys(customizer: *StatusCustomizer, ctx: *Context) void {
    customizer.drawn = false;
    if (!customizer.open) return;
    for (ctx.frame_events()) |*event| {
        if (event.handled or event.data != .key) continue;
        if (event.data.key.code != .escape) continue;
        customizer.open = false;
        ctx.handle(event, @src());
        ctx.refresh(@src());
        return;
    }
}

/// Ends the frame. A card without its row closes, so that it takes no key while it is hidden.
pub fn close_hidden(customizer: *StatusCustomizer) void {
    if (!customizer.drawn) customizer.open = false;
}

/// Reads the presses at the row, then draws the open card. `template`: the format in use.
pub fn draw(
    customizer: *StatusCustomizer,
    ctx: *Context,
    row_id: titan.Id,
    template: []const u8,
) Error!void {
    customizer.drawn = true;
    const row = ctx.box_of(row_id) orelse return;
    customizer.read_presses(ctx, row);
    if (!customizer.open) return;
    const scale = ctx.metrics.line / 20;
    const width = @min(CARD_PX * scale, row.width);
    const x = std.math.clamp(
        row.x + (row.width - width) / 2,
        0,
        @max(0, ctx.metrics.size.width - width),
    );
    const height = @min(card_height(ctx), @max(ctx.metrics.line, row.y - 2 * EDGE_PX * scale));
    const card = try elements.open(ctx).begin_and_close(ctx, div().at(@src())
        .anchored().left(x).top(row.y - EDGE_PX * scale - height).layer(.menu).popup_shadow()
        .semantic(.group).accessible_label("Status bar customizer").tag("status_customizer")
        .flex_col().w(.{ .fixed = width }).h(.{ .fixed = height }).p(.row_gap).overflow_hidden()
        .border_1().border_color(.border_focus).overlay_border().rounded(.card).bg(.surface));
    defer card.end(ctx);
    customizer.card = card.id;
    {
        const header = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).w(.grow)
            .items_center().gap(.md));
        defer header.end(ctx);
        _ = try titan.label(ctx, @src(), "Customize status bar", .{
            .color = .strong,
            .wrap = .none,
        });
        try titan.spacer(ctx, @src(), .none);
        if (try titan.IconButton.button(ctx, @src(), .close, .{
            .tag = "status_customizer_close",
            .tooltip_text = "Close",
            .accessible_label = "Close status bar customizer",
        })) {
            customizer.open = false;
            ctx.refresh(@src());
        }
    }
    const list = try elements.open(ctx).begin_and_close(ctx, div().at(@src())
        .tag("status_customizer_list").flex_col().w(.grow).h(.grow).overflow_y_scroll());
    defer list.end(ctx);
    if (try draw_zones(ctx, template)) |layout| customizer.chosen = layout;
}

fn card_height(ctx: *const Context) f32 {
    const lines: f32 = @floatFromInt(zones.ITEM_COUNT + 3);
    return lines * (ctx.metrics.control_height(.medium) + 2 * ctx.metrics.line / 20) +
        3 * ctx.metrics.gap(.row_gap);
}

fn read_presses(customizer: *StatusCustomizer, ctx: *Context, row: titan.metrics.Rect) void {
    for (ctx.frame_events()) |*event| {
        if (event.handled or event.data != .mouse) continue;
        const mouse = event.data.mouse;
        if (mouse.action != .press) continue;
        if (mouse.button == .right and row.contains(mouse.position)) {
            customizer.open = !customizer.open;
            ctx.handle(event, @src());
            ctx.refresh(@src());
            continue;
        }
        if (!customizer.open) continue;
        const box = ctx.box_of(customizer.card) orelse continue;
        if (box.contains(mouse.position)) continue;
        customizer.open = false;
        ctx.refresh(@src());
    }
}

/// A note, one line for each item with its four zones, then Reset. The new layout after a click.
/// The zones of a custom template that an edit would cut are locked: only Convert and Reset
/// replace it.
pub fn draw_zones(ctx: *Context, template: []const u8) Error!?ZoneLayout {
    const layout: ZoneLayout = .parse(template);
    const locked = zones.is_lossy_custom(template);
    var next = layout;
    var changed = false;
    {
        // The line keeps its height in both states: the lines below do not move.
        const line = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).w(.grow)
            .h(.{ .fixed = ctx.metrics.control_height(.medium) }).items_center()
            .overflow_hidden());
        defer line.end(ctx);
        _ = try titan.label(ctx, @src(), if (locked) LOCKED_NOTE else ZONES_NOTE, .{
            .tag = "status_zones_note",
            .role = .small,
            .color = if (locked) .text else .muted,
            .wrap = .none,
        });
    }
    for (std.enums.values(StatusItem), 0..) |item, index| {
        const line = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).key(index)
            .w(.grow).items_center().gap(.xs));
        defer line.end(ctx);
        const current = layout.zones.get(item);
        _ = try titan.label(ctx, @src(), item.label(), .{
            .key = .{ .number = index },
            .color = if (current == .hidden) .muted else .text,
            .wrap = .none,
        });
        try titan.spacer(ctx, @src(), .none);
        for (std.enums.values(StatusZone)) |zone| {
            var tag_buffer: [TAG_BYTES_MAX]u8 = undefined;
            const tag = std.mem.print(&tag_buffer, "status_zone_{t}_{t}", .{ item, zone }) catch
                unreachable;
            if (try titan.Button.draw(ctx, @src(), zone.label(), .{
                .key = .{ .number = index * std.enums.values(StatusZone).len +
                    @backingInt(zone) },
                .tag = tag,
                .variant = .subtle,
                .size = .medium,
                .role = .small,
                .on = zone == current,
                .disabled = locked,
            }) and zone != current) {
                next.assign(item, zone);
                changed = true;
            }
        }
    }
    const actions = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).w(.grow)
        .items_center().gap(.sm));
    defer actions.end(ctx);
    if (locked and try titan.Button.draw(ctx, @src(), "Convert to zones", .{
        .tag = "status_zones_convert",
        .size = .medium,
        .role = .small,
    })) changed = true;
    if (try titan.Button.draw(ctx, @src(), "Reset to default", .{
        .tag = "status_zones_reset",
        .size = .medium,
        .role = .small,
        .disabled = !locked and layout.same_row(&.default),
    })) {
        next = .default;
        changed = true;
    }
    if (!changed) return null;
    ctx.refresh(@src());
    return next;
}
