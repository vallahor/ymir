//! The status menu and the handle on the top edge of the prompt.
const StatusMore = @This();
const ymui = @import("ymui");
const Context = ymui.Context;
const Error = ymui.context.Error;

opener: ymui.Id = .none,
card: ymui.Id = .none,

pub const Action = enum { none, opened, skills };
pub const Skills = enum { loading, empty, ready };

pub fn focused(menu: StatusMore, ctx: *const Context) bool {
    return menu.opener != .none and ctx.focus == menu.opener;
}

/// Take dismissal before pane focus, shortcuts and the prompt. A press has a separate
/// synthetic focus event; neither event may reach the control behind the menu.
pub fn take_input(menu: *StatusMore, ctx: *Context, ready: bool) Action {
    if (menu.card == .none) return .none;
    for (ctx.frame_events()) |*event| {
        if (event.handled) continue;
        switch (event.data) {
            .key => |key| {
                ctx.handle(event, @src());
                if (!key.mods.is_none() or key.action != .press) continue;
                const activate = key.code == .enter or (key.code == .codepoint and
                    key.codepoint == ' ');
                if (key.code != .escape and !(ready and activate)) continue;
                menu.card = .none;
                ctx.focus_from_keyboard(menu.opener, @src());
                return if (activate) .skills else .none;
            },
            .mouse => |mouse| {
                if (mouse.action != .press) continue;
                for ([_]ymui.Id{ menu.opener, menu.card }) |id| {
                    const box = ctx.box_of(id) orelse continue;
                    if (box.contains(mouse.position)) break;
                } else {
                    ctx.drop_presses(@src());
                    menu.card = .none;
                    ctx.refresh(@src());
                    return .none;
                }
            },
            .paste, .compose, .drop => ctx.handle(event, @src()),
            else => {},
        }
    }
    return .none;
}

const MORE_TAB_TOP = 32;
const MORE_TAB_FEET = 12;
const MORE_DOTS_DROP = 3;
const MORE_TAB_OVER = 8;
const PLAIN_WIDTH = 24;

/// Space before or after the reserved handle and its two feet.
pub fn flank(row_width: f32, scale: f32) f32 {
    return (row_width - (MORE_TAB_TOP + 2 * MORE_TAB_FEET) * scale) / 2;
}

/// Widths before rounding, in the same coordinate system as the centered prompt.
pub fn draw(
    menu: *StatusMore,
    ctx: *Context,
    skills: Skills,
    row_width: f32,
    leading: f32,
) Error!Action {
    const scale = ctx.metrics.line / 20;
    const slot = (MORE_TAB_TOP + 2 * MORE_TAB_FEET) * scale;
    const free = @max(0, flank(row_width, scale) - leading);
    const center = leading + free + slot / 2;
    const tab = @abs(center - row_width / 2) < scale;
    const width = (if (tab) @as(f32, MORE_TAB_TOP) else PLAIN_WIDTH) * scale;
    _ = try ymui.row_begin(ctx, @src(), .{
        .width = .{ .fixed = free + slot },
        .height = .{ .fixed = ctx.metrics.line },
        .align_x = .end,
    });
    defer ymui.row_end(ctx);
    _ = try ymui.row_begin(ctx, @src(), .{
        .tag = "more_slot",
        .width = .{ .fixed = slot },
        .height = .{ .fixed = ctx.metrics.line },
        .align_x = .center,
        .align_y = .center,
    });
    defer ymui.row_end(ctx);
    const id = try ctx.make_id(@src(), .none);
    if (menu.opener != id) menu.* = .{ .opener = id };
    const hit = try ymui.element.interact(ctx, @src(), id, .{ .tab_index = 1 });
    const opening = hit.fired() and menu.card == .none;
    if (hit.fired()) {
        menu.card = .none;
        ctx.refresh(@src());
    }
    const open = opening or menu.card != .none;
    const lit = open or hit.hovered or hit.ring;
    try ymui.element.box_open(ctx, id, .{
        .tag = "status_more",
        .semantic = .button,
        .accessible_label = "More",
        .states = hit.states(open, false),
        .width = .{ .fixed = width },
        .height = .{ .fixed = ctx.metrics.line },
        .align_x = .center,
        .align_y = if (tab) .end else .center,
    });
    defer ymui.box_end(ctx);

    // The plain hover square is taller than the hit row. The centered tab has no square.
    const half_line = ctx.metrics.line / 2;
    _ = try ymui.box_begin(ctx, @src(), .{
        .tag = if (tab) "more_tab" else "more_plain",
        .width = .{ .fixed = width },
        .height = .{ .fixed = if (tab) half_line + MORE_TAB_OVER * scale else width },
        .align_x = .center,
        .align_y = if (tab) .end else .center,
        .fill = if (!tab and lit) .hover else .none,
        .radius = if (tab) .none else .inner,
        .composer_hill = if (tab) .{ .scale = scale, .hot = lit } else null,
    });
    _ = try ymui.row_begin(ctx, @src(), .{
        .height = .{ .fixed = if (tab) 2 * (half_line - MORE_DOTS_DROP * scale) else width },
        .align_y = .center,
    });
    _ = try ymui.label(ctx, @src(), "⋯", .{
        .tag = "more_dots",
        .color = if (lit) .text else .muted,
        .icon = .more,
        .icon_size = .medium,
        .wrap = .none,
    });
    ymui.row_end(ctx);
    ymui.box_end(ctx);
    if (!open) {
        if (hit.hovered) try ymui.tooltip_styled(ctx, id, "Skills, plugins", .above, .subtle);
        return .none;
    }
    var options: ymui.layer.LayerOptions = .{ .placement = .above, .trap = true };
    options.card.tag = "status_more_menu";
    menu.card = try ymui.layer_begin(ctx, @src(), options);
    defer ymui.layer_end(ctx);
    if (try ymui.list_item(ctx, @src(), "Skills", .{
        .tag = "status_more_skills",
        .selected = skills == .ready,
        .disabled = skills != .ready,
    })) {
        menu.card = .none;
        ctx.refresh(@src());
        return .skills;
    }
    if (skills != .ready) {
        const reason = if (skills == .loading) "Loading skills…" else "No skills available";
        _ = try ymui.label(ctx, @src(), reason, .{ .role = .small, .color = .muted });
    }
    return if (opening) .opened else .none;
}
