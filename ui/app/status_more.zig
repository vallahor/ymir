//! The status menu and the handle on the top edge of the prompt.
const StatusMore = @This();
const std = @import("std");
const skills_menu = @import("skills_menu.zig");
const Palette = @import("palette.zig").Palette;
const native_subscription = @import("settings_providers.zig").native_subscription;
const ymui = @import("ymui");
const Context = ymui.Context;
const Error = ymui.context.Error;

opener: ymui.Id = .none,
card: ymui.Id = .none,
list: ymui.Id = .none,
sub_list: ymui.Id = .none,
/// The hover card of a skill in the Skills list.
skill_card: ymui.Id = .none,
viewport: ymui.metrics.Size = .{ .width = 0, .height = 0 },

plugins_open: bool = false,
requested: bool = false,

pub const Action = enum {
    none,
    opened,
    closed,
    skills,
    subscription,
    trust,
    compact,
    compress,
    held_continue,
};
pub const Choice = union(enum) { skill: skills_menu.Choice, subscription };
pub const Skills = enum { loading, empty, ready };

pub fn focused(menu: StatusMore, ctx: *const Context) bool {
    return menu.opener != .none and ctx.focus == menu.opener;
}

/// Take dismissal before pane focus, shortcuts and the prompt. A press has a separate
/// synthetic focus event; neither event may reach the control behind the menu. A press after
/// a key of the open list waits: the caller calls again after the list took its keys, because
/// a key can open a modal that takes the press.
pub fn take_input(menu: *StatusMore, ctx: *Context, ready: bool, list_open: bool) Action {
    if (menu.card == .none) return .none;
    var list_keys = false;
    for (ctx.frame_events()) |*event| {
        if (event.handled) continue;
        switch (event.data) {
            .key => |key| {
                if (list_open and key.mods.is_none()) switch (key.code) {
                    .enter, .up, .down, .left, .right, .home, .end, .escape => {
                        list_keys = true;
                        continue;
                    },
                    else => {},
                };
                ctx.handle(event, @src());
                if (!key.mods.is_none() or key.action != .press) continue;
                const activate = key.code == .enter or (key.code == .codepoint and
                    key.codepoint == ' ');
                if (menu.plugins_open) {
                    if (activate) {
                        ctx.drop_presses(@src());
                        return .subscription;
                    }
                    if (key.code == .escape or key.code == .left) {
                        menu.plugins_open = false;
                        menu.list = .none;
                        ctx.focus_from_keyboard(menu.opener, @src());
                        ctx.refresh(@src());
                    }
                    continue;
                }
                if (key.code == .right and !list_open) {
                    menu.plugins_open = true;
                    ctx.refresh(@src());
                    continue;
                }
                if (key.code != .escape and !(ready and activate)) continue;
                if (!activate) menu.close();
                ctx.focus_from_keyboard(menu.opener, @src());
                return if (activate) .skills else .closed;
            },
            .mouse => |mouse| {
                if (mouse.action != .press) continue;
                if (list_keys) return .none;
                const ids = [_]ymui.Id{
                    menu.opener, menu.card, menu.list, menu.sub_list, menu.skill_card,
                };
                for (ids) |id| {
                    const box = ctx.box_of(id) orelse continue;
                    if (box.contains(mouse.position)) break;
                } else {
                    ctx.drop_presses(@src());
                    menu.close();
                    ctx.refresh(@src());
                    return .closed;
                }
            },
            .paste, .compose, .drop => ctx.handle(event, @src()),
            else => {},
        }
    }
    return .none;
}

pub fn close(menu: *StatusMore) void {
    menu.* = .{ .opener = menu.opener };
}

const MORE_TAB_TOP = 32;
const MORE_TAB_FEET = 12;
const MORE_DOTS_DROP = 3;
const MORE_TAB_OVER = 8;
const PLAIN_WIDTH = 24;

/// Space before or after the reserved handle and its two feet.
pub fn flank(row_width: f32, scale: f32) f32 {
    return (row_width - slot_width(scale)) / 2;
}

fn hill_color(theme: *const ymui.command.Theme, lit: bool) ymui.command.Rgba {
    if (theme.tone == .light) {
        // A white wash disappears on a light surface. Match Targino contrast in SDL captures.
        var ink = theme.rgba(.text);
        ink.a = if (lit) 13 else 5;
        return ink;
    }
    return .{ .r = 255, .g = 255, .b = 255, .a = if (lit) 12 else 6 };
}

/// Widths before rounding, in the same coordinate system as the centered prompt. `trust`:
/// the root of the untrusted working tree; its Trust button sits in the gap left of "…".
pub const Held = struct {
    count: u32,
    items: []const u8,
};

pub fn draw(
    menu: *StatusMore,
    ctx: *Context,
    row_width: f32,
    leading: f32,
    trust: ?[]const u8,
    held: ?Held,
) Error!Action {
    const free = @max(0, flank(row_width, ctx.metrics.line / 20) - leading);
    return menu.draw_at(ctx, row_width, leading, .{
        .free = free,
        .trust = trust,
        .held = held,
    });
}

pub fn slot_width(scale: f32) f32 {
    return (MORE_TAB_TOP + 2 * MORE_TAB_FEET) * scale;
}

pub const Placement = struct {
    free: f32,
    trust: ?[]const u8,
    held: ?Held = null,
};

/// Draw the handle at its measured position. `free` is the gap just before the handle.
pub fn draw_at(
    menu: *StatusMore,
    ctx: *Context,
    row_width: f32,
    leading: f32,
    placement: Placement,
) Error!Action {
    const scale = ctx.metrics.line / 20;
    const slot = slot_width(scale);
    const free = placement.free;
    const center = leading + free + slot / 2;
    const tab = @abs(center - row_width / 2) < scale;
    const width = (if (tab) @as(f32, MORE_TAB_TOP) else PLAIN_WIDTH) * scale;
    _ = try ymui.row_begin(ctx, @src(), .{
        .width = .{ .fixed = free + slot },
        .height = .{ .fixed = ctx.metrics.line },
        .align_x = .end,
    });
    defer ymui.row_end(ctx);
    var held_fired = false;
    var left_free = free;
    if (placement.trust != null) {
        const trust_w = trust_width(ctx, scale);
        if (trust_w <= left_free) left_free -= trust_w;
    }
    if (placement.held) |held| {
        held_fired = try draw_held(ctx, held, left_free, scale);
    }
    const trusted = if (placement.trust) |root| try draw_trust(ctx, root, free, scale) else false;
    _ = try ymui.row_begin(ctx, @src(), .{
        .tag = "more_slot",
        .width = .{ .fixed = slot },
        .height = .{ .fixed = ctx.metrics.line },
        .align_x = .center,
        .align_y = .center,
    });
    defer ymui.row_end(ctx);
    const id = try ctx.make_id(@src(), .none);
    if (menu.opener != id) menu.* = .{ .opener = id, .requested = menu.requested };
    const hit = try ymui.element.interact(ctx, @src(), id, .{ .tab_index = 1 });
    const opening = hit.fired() and menu.card == .none;
    if (hit.fired()) {
        menu.close();
        ctx.refresh(@src());
    }
    const open = opening or menu.requested or menu.card != .none;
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
        .composer_hill = if (tab) .{
            .scale = scale,
            .color = hill_color(&ctx.options.theme, lit),
        } else null,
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
    if (trusted) return .trust;
    if (held_fired) return .held_continue;
    if (!open) {
        if (hit.hovered) try ymui.Tooltip.new(id).text("Skills, plugins").side(.above).show(ctx);
        return if (hit.fired()) .closed else .none;
    }
    return if (opening) .opened else .none;
}

const TRUST_LABEL = "Not trusted · Trust";
const TRUST_TIP = "{s} is not trusted yet: its AGENTS.md, skills, .ymir/checks.json, " ++
    ".ymir/roots.json and shared settings do not reach the agent.\nTrust it only if you know " ++
    "where it comes from (also /ymir-trust or ymir-server --trust DIR)";
const TRUST_TIP_BYTES_MAX = 1024;
const HELD_LABEL_BYTES_MAX = 64;
const HELD_TIP_BYTES_MAX = 2048;
const HELD_TIP = "Mail that arrived while this session was closed:\n{s}\n" ++
    "Continue starts a turn with it; a prompt takes it too";

fn trust_width(ctx: *Context, scale: f32) f32 {
    return ctx.text_size(.small, TRUST_LABEL).width + 20 * scale;
}

/// The Continue button for held mail: sits in the gap before the handle when it fits.
fn draw_held(ctx: *Context, held: Held, free: f32, scale: f32) Error!bool {
    if (held.count == 0) return false;
    const gap = 8 * scale;
    const room = free - 2 * gap;
    var label_buf: [HELD_LABEL_BYTES_MAX]u8 = undefined;
    var label = std.mem.print(&label_buf, "Continue · {d} waiting", .{held.count}) catch
        return false;
    var width = ctx.text_size(.small, label).width + 12 * scale;
    if (width > room) {
        label = std.mem.print(&label_buf, "Continue · {d}", .{held.count}) catch return false;
        width = ctx.text_size(.small, label).width + 12 * scale;
    }
    if (width > room) return false;
    const id = try ctx.make_id(@src(), .none);
    const hit = try ymui.element.interact(ctx, @src(), id, .{});
    try ymui.element.box_open(ctx, id, .{
        .tag = "status_held_continue",
        .semantic = .button,
        .accessible_label = label,
        .states = hit.states(false, false),
        .width = .{ .fixed = width },
        .height = .{ .fixed = ctx.metrics.line },
        .align_x = .center,
        .align_y = .center,
        .fill = if (hit.hovered) .hover else .input,
        .border = .thin,
        .border_color = if (hit.hovered) .border_focus else .border,
        .overlay_border = true,
        .radius = .inner,
    });
    _ = try ymui.label(ctx, @src(), label, .{
        .role = .small,
        .color = if (hit.hovered) .strong else .text,
        .wrap = .none,
    });
    ymui.box_end(ctx);
    if (hit.hovered) {
        var tip_buf: [HELD_TIP_BYTES_MAX]u8 = undefined;
        const tip = std.mem.print(&tip_buf, HELD_TIP, .{held.items}) catch held.items;
        try ymui.Tooltip.new(id).text(tip).side(.above).show(ctx);
    }
    _ = try ymui.box_begin(ctx, @src(), .{ .width = .{ .fixed = gap } });
    ymui.box_end(ctx);
    return hit.fired();
}

/// The Trust button: one click asks the agent to trust its working tree. It shows only when
/// it fits in `free`, the gap before the handle.
fn draw_trust(ctx: *Context, root: []const u8, free: f32, scale: f32) Error!bool {
    const width = ctx.text_size(.small, TRUST_LABEL).width + 12 * scale;
    const gap = 8 * scale;
    if (width > free - 2 * gap) return false;
    const id = try ctx.make_id(@src(), .none);
    const hit = try ymui.element.interact(ctx, @src(), id, .{});
    try ymui.element.box_open(ctx, id, .{
        .tag = "status_trust",
        .semantic = .button,
        .accessible_label = TRUST_LABEL,
        .states = hit.states(false, false),
        .width = .{ .fixed = width },
        .height = .{ .fixed = ctx.metrics.line },
        .align_x = .center,
        .align_y = .center,
        .fill = if (hit.hovered) .hover else .input,
        .border = .thin,
        .border_color = if (hit.hovered) .border_focus else .border,
        .overlay_border = true,
        .radius = .inner,
    });
    _ = try ymui.label(ctx, @src(), TRUST_LABEL, .{
        .role = .small,
        .color = if (hit.hovered) .strong else .text,
        .wrap = .none,
    });
    ymui.box_end(ctx);
    if (hit.hovered) {
        var buffer: [TRUST_TIP_BYTES_MAX]u8 = undefined;
        const folder = if (root.len > 0) root else "The working tree";
        const tip = std.mem.print(&buffer, TRUST_TIP, .{folder}) catch folder;
        try ymui.Tooltip.new(id).text(tip).side(.above).show(ctx);
    }
    _ = try ymui.box_begin(ctx, @src(), .{ .width = .{ .fixed = gap } });
    ymui.box_end(ctx);
    return hit.fired();
}

const Tab = enum { skills, plugins, payload, profiler };
/// The bar's height and its gap above the status row; the Skills list has the same gap
/// above the bar.
const BAR_HEIGHT = 30;
const BAR_GAP = 4;

/// Skills uses the session catalog. Plugins lists built-in integrations.
pub fn draw_bar(
    menu: *StatusMore,
    ctx: *Context,
    row_id: ymui.Id,
    availability: Skills,
    loaded: u32,
    picker: *skills_menu.SkillsMenu,
    palette: *const Palette,
) (Error || std.mem.Allocator.Error)!?Choice {
    // Absolute layer origins use solved boxes. A resize needs the new opener box.
    if (!std.meta.eql(menu.viewport, ctx.metrics.size)) {
        menu.viewport = ctx.metrics.size;
        ctx.refresh(@src());
    }
    const row = ctx.box_of(row_id) orelse return null;
    const anchor = ctx.box_of(menu.opener) orelse {
        if (menu.requested) ctx.refresh(@src());
        return null;
    };
    menu.requested = false;
    const scale = ctx.metrics.line / 20;
    var buffer: [32]u8 = undefined;
    const skills = std.mem.print(&buffer, "Skills ({d})", .{loaded}) catch unreachable;
    const labels = [_][]const u8{ skills, "Plugins", "Payload", "Profiler" };
    var widths: [labels.len]f32 = undefined;
    var width = 6 * scale;
    for (labels, &widths) |label, *extent| {
        extent.* = ctx.text_size(.small, label).width + 24 * scale;
        width += extent.*;
    }
    const x_max = @max(row.x, row.x + row.width - width);
    const x = std.math.clamp(anchor.center().x - width / 2, row.x, x_max);
    menu.card = try ymui.Overlay.new()
        .origin(.{ .x = x, .y = row.y - (BAR_HEIGHT + BAR_GAP) * scale })
        .shadow(true)
        .trap(true)
        .card(.{
            .tag = "status_more_menu",
            .direction = .row,
            .width = .{ .fixed = width },
            .height = .{ .fixed = BAR_HEIGHT * scale },
            .padding = .tab_gap,
            .fill = .surface,
            .border = .thin,
            .border_color = .border_focus,
            .radius = .pill,
        })
        .begin(ctx, @src());
    defer ymui.Overlay.end(ctx);
    menu.list = .none;
    menu.sub_list = .none;
    menu.skill_card = .none;
    var choice: ?Choice = null;
    inline for (std.enums.values(Tab), 0..) |tab, i| {
        const id = try ctx.make_id(@src(), .{ .number = i });
        const usable = tab == .plugins or (tab == .skills and availability == .ready);
        const hit = try ymui.element.interact(ctx, @src(), id, .{ .disabled = !usable });
        if (hit.fired()) {
            switch (tab) {
                .skills => {
                    menu.plugins_open = false;
                    if (picker.shown) picker.close() else picker.open();
                },
                .plugins => {
                    picker.close();
                    menu.plugins_open = !menu.plugins_open;
                },
                .payload, .profiler => unreachable,
            }
            ctx.refresh(@src());
        }
        const selected = switch (tab) {
            .skills => picker.shown,
            .plugins => menu.plugins_open,
            .payload, .profiler => false,
        };
        const hot = hit.hovered or hit.ring;
        try ymui.element.box_open(ctx, id, .{
            .tag = "status_more_" ++ @tagName(tab),
            .semantic = .button,
            .accessible_label = labels[i],
            .states = hit.states(selected, !usable),
            .width = .{ .fixed = widths[i] },
            .height = .{ .fixed = 24 * scale },
            .align_x = .center,
            .align_y = .center,
            .fill = if (selected) .selection else if (hot) .hover else .none,
            .radius = .pill,
        });
        _ = try ymui.label(ctx, @src(), labels[i], .{
            .role = .small,
            .color = if (!usable) .faint else if (hot or selected) .strong else .muted,
            .wrap = .none,
        });
        if (!usable) try ymui.Tooltip.new(id)
            .text(switch (tab) {
                .skills => if (availability == .loading)
                    "Loading skills…"
                else
                    "No skills found for this project (Settings → Skills)",
                .plugins => unreachable,
                .payload => "Payload inspection is not available in this client",
                .profiler => "Profiling is not available in this client",
            })
            .side(.above)
            .show(ctx);
        if (tab == .skills and selected) {
            if (ctx.box_of(id)) |chip| {
                var status_box = row;
                status_box.y = row.y - (BAR_HEIGHT + BAR_GAP) * scale;
                if (try picker.draw_anchored(ctx, palette, chip, status_box)) |skill| {
                    choice = .{ .skill = skill };
                }
                menu.list = picker.card;
                menu.sub_list = picker.sub_card;
                menu.skill_card = picker.detail_card;
            } else ctx.refresh(@src());
        }
        ymui.box_end(ctx);
    }
    if (menu.plugins_open) {
        const bar_top = row.y - (BAR_HEIGHT + BAR_GAP) * scale;
        if (try menu.draw_plugins(ctx, row, x + width / 2, bar_top, scale)) {
            return .subscription;
        }
    }
    return choice;
}

fn draw_plugins(
    menu: *StatusMore,
    ctx: *Context,
    row: ymui.metrics.Rect,
    center_x: f32,
    bar_top: f32,
    scale: f32,
) Error!bool {
    const name = native_subscription.name;
    const width = @min(row.width, @max(260 * scale, ctx.text_size(.ui, name).width + 24 * scale));
    const height = 28 * scale;
    const gap: f32 = @floatFromInt(ctx.metrics.space(.tab_gap));
    menu.list = try ymui.Overlay.new()
        .origin(.{
            .x = std.math.clamp(center_x - width / 2, row.x, row.x + (row.width - width)),
            .y = @max(0, bar_top - BAR_GAP * scale - height - 2 * gap),
        })
        .card(.{
            .tag = "status_plugins",
            .direction = .column,
            .width = .{ .fixed = width },
            .padding = .tab_gap,
            .fill = .surface,
            .border = .thin,
            .border_color = .border_focus,
            .radius = .card,
        })
        .begin(ctx, @src());
    defer ymui.Overlay.end(ctx);
    const id = try ctx.make_id(@src(), .none);
    const hit = try ymui.element.interact(ctx, @src(), id, .{});
    try ymui.element.box_open(ctx, id, .{
        .tag = "plugin_subscription",
        .semantic = .button,
        .accessible_label = name,
        .states = hit.states(false, false),
        .width = .grow,
        .height = .{ .fixed = height },
        .padding_x = .sm,
        .align_y = .center,
        .clip_x = true,
        .fill = if (hit.hovered or hit.ring) .hover else .none,
        .radius = .inner,
    });
    _ = try ymui.label(ctx, @src(), name, .{ .wrap = .none });
    ymui.box_end(ctx);
    return hit.fired();
}
