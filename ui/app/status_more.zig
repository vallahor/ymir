//! The status menu and the handle on the top edge of the prompt.
const StatusMore = @This();
const std = @import("std");
const skills_menu = @import("skills_menu.zig");
const Palette = @import("palette.zig").Palette;
const native_subscription = @import("settings_providers.zig").native_subscription;
const ymir_client = @import("ymir_client");
const wire = ymir_client.wire;
const format = ymir_client.usage_format;
const ymui = @import("ymui");
const elements = ymui.elements;
const div = elements.div;
const Context = ymui.Context;
const Error = ymui.context.Error;

/// The scope shown in the status Usage popover.
pub const UsageScope = enum(u8) { session, project };
/// The fetch state of the status Usage popover.
pub const UsageFetch = enum(u8) { idle, requested, loading, ready, failed, no_session };
/// Top models displayed in the status Usage popover.
pub const USAGE_MODELS_MAX = 4;
/// Segments displayed in the status Payload inspector popover.
pub const PAYLOAD_SEGMENTS_MAX = 8;
fn Text(comptime capacity: u16) type {
    return struct {
        const Self = @This();
        bytes: [capacity]u8 = undefined,
        len: u16 = 0,

        fn set(text: *Self, value: []const u8) void {
            const n = @min(value.len, capacity);
            @memcpy(text.bytes[0..n], value[0..n]);
            text.len = @intCast(n);
        }

        fn print(text: *Self, comptime fmt_str: []const u8, args: anytype) void {
            var writer: std.Io.Writer = .fixed(&text.bytes);
            writer.print(fmt_str, args) catch |err| switch (err) {
                error.WriteFailed => {},
            };
            text.len = @intCast(writer.end);
        }

        pub fn get(text: *const Self) []const u8 {
            return text.bytes[0..text.len];
        }
    };
}

pub const UsageModel = struct {
    name: Text(64) = .{},
    provider: Text(32) = .{},
    cost_usd: f64 = 0,
    total_tokens: u64 = 0,
    model_calls: u64 = 0,
};

pub const UsageSnapshot = struct {
    cost_total: f64 = 0,
    cost_reported: f64 = 0,
    cost_estimated: f64 = 0,
    cache_savings: f64 = 0,
    input_tokens: u64 = 0,
    output_tokens: u64 = 0,
    cache_read_tokens: u64 = 0,
    cache_write_tokens: u64 = 0,
    total_tokens: u64 = 0,
    model_calls: u64 = 0,
    sessions_count: u64 = 0,
    models: [USAGE_MODELS_MAX]UsageModel = @splat(.{}),
    models_len: u8 = 0,
};

pub const PayloadSegment = struct {
    label: Text(48) = .{},
    bytes: u64 = 0,
    tokens: u64 = 0,
    preview: Text(160) = .{},
};

pub const PayloadSnapshot = struct {
    model: Text(64) = .{},
    provider: Text(32) = .{},
    total_bytes: u64 = 0,
    total_tokens: u64 = 0,
    segments: [PAYLOAD_SEGMENTS_MAX]PayloadSegment = @splat(.{}),
    segments_len: u8 = 0,
    raw_preview: Text(1024) = .{},
};

opener: ymui.Id = .none,
card: ymui.Id = .none,
list: ymui.Id = .none,
sub_list: ymui.Id = .none,
/// The hover card of a skill in the Skills list.
skill_card: ymui.Id = .none,
viewport: ymui.metrics.Size = .{ .width = 0, .height = 0 },

plugins_open: bool = false,
usage_open: bool = false,
payload_open: bool = false,
payload_ready: bool = false,
payload_requested: bool = false,
payload_data: PayloadSnapshot = .{},
payload_height: f32 = 0,
payload_rev: u32 = 0,
payload_drawn_rev: u32 = 0,
usage_scope: UsageScope = .session,
usage_fetch: UsageFetch = .idle,
usage_data: UsageSnapshot = .{},
usage_error: Text(160) = .{},
usage_session_hash: u64 = 0,
usage_height: f32 = 0,
usage_rev: u32 = 0,
usage_drawn_rev: u32 = 0,
open_usage_settings: ?UsageScope = null,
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
                if (menu.usage_open) {
                    if (key.code == .escape) {
                        menu.usage_open = false;
                        menu.list = .none;
                        ctx.focus_from_keyboard(menu.opener, @src());
                        ctx.refresh(@src());
                    }
                    continue;
                }
                if (menu.payload_open) {
                    if (key.code == .escape) {
                        menu.payload_open = false;
                        menu.list = .none;
                        ctx.focus_from_keyboard(menu.opener, @src());
                        ctx.refresh(@src());
                    }
                    continue;
                }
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
    menu.* = .{
        .opener = menu.opener,
        .payload_ready = menu.payload_ready,
        .payload_data = menu.payload_data,
        .payload_rev = menu.payload_rev,
    };
}

/// Returns true once when the Payload popover was opened and needs fresh last-request data.
pub fn take_payload_fetch(menu: *StatusMore) bool {
    if (!menu.payload_requested) return false;
    menu.payload_requested = false;
    return true;
}

/// Stores a structured last-request payload snapshot without heap allocations.
pub fn set_payload(menu: *StatusMore, snap: PayloadSnapshot) void {
    menu.payload_data = snap;
    menu.payload_ready = true;
    menu.payload_requested = false;
    menu.invalidate_payload_layout();
}

/// Stores a raw JSON last-request payload preview without heap allocations.
pub fn set_payload_json(
    menu: *StatusMore,
    model: []const u8,
    provider: []const u8,
    raw_json: []const u8,
) void {
    var snap: PayloadSnapshot = .{
        .total_bytes = raw_json.len,
    };
    snap.model.set(model);
    snap.provider.set(provider);
    snap.raw_preview.set(raw_json);
    menu.set_payload(snap);
}

pub fn clear_payload(menu: *StatusMore) void {
    menu.payload_data = .{};
    menu.payload_ready = false;
    menu.payload_requested = false;
    menu.invalidate_payload_layout();
}

fn invalidate_payload_layout(menu: *StatusMore) void {
    menu.payload_height = 0;
    menu.payload_rev +%= 1;
}
/// Returns the scope to fetch once when the Usage popover needs fresh data.
pub fn take_usage_fetch(menu: *StatusMore) ?UsageScope {
    if (menu.usage_fetch != .requested) return null;
    menu.usage_fetch = .loading;
    return menu.usage_scope;
}

/// Stores a summary reply for the Usage popover without heap allocations.
pub fn set_usage_summary(menu: *StatusMore, summary: wire.XUsageSummaryResult) void {
    var snap: UsageSnapshot = .{
        .cost_total = summary.cost.total,
        .cost_reported = summary.cost.provider_reported_usd,
        .cost_estimated = summary.cost.estimated_usd,
        .cache_savings = summary.cost.cache_savings,
        .input_tokens = summary.totals.input_tokens,
        .output_tokens = summary.totals.output_tokens,
        .cache_read_tokens = summary.totals.cache_read_tokens,
        .cache_write_tokens = summary.totals.cache_write_tokens,
        .total_tokens = summary.totals.total_tokens,
        .model_calls = summary.totals.model_calls,
        .sessions_count = summary.totals.sessions_count,
    };
    const rows = summary.rows;
    var used_mask: [64]bool = @splat(false);
    const limit = @min(rows.len, used_mask.len);
    var out_len: u8 = 0;
    while (out_len < USAGE_MODELS_MAX and out_len < limit) {
        var best: ?usize = null;
        for (0..limit) |i| {
            if (used_mask[i]) continue;
            if (best) |b| {
                const a_row = rows[i];
                const b_row = rows[b];
                const better = if (a_row.cost.total != b_row.cost.total)
                    a_row.cost.total > b_row.cost.total
                else
                    a_row.totals.total_tokens > b_row.totals.total_tokens;
                if (better) best = i;
            } else {
                best = i;
            }
        }
        const idx = best orelse break;
        used_mask[idx] = true;
        const row = rows[idx];
        var item: UsageModel = .{
            .cost_usd = row.cost.total,
            .total_tokens = row.totals.total_tokens,
            .model_calls = row.totals.model_calls,
        };
        item.name.set(if (row.label.len > 0) row.label else row.key);
        item.provider.set(row.provider);
        snap.models[out_len] = item;
        out_len += 1;
    }
    snap.models_len = out_len;
    menu.usage_data = snap;
    menu.usage_error.len = 0;
    menu.usage_fetch = .ready;
    menu.invalidate_usage_layout();
}

pub fn set_usage_failed(menu: *StatusMore, message: []const u8) void {
    menu.usage_fetch = .failed;
    menu.usage_error.set(if (message.len > 0) message else "The host did not send usage");
    menu.invalidate_usage_layout();
}

pub fn set_usage_no_session(menu: *StatusMore) void {
    menu.usage_fetch = .no_session;
    menu.invalidate_usage_layout();
}

fn invalidate_usage_layout(menu: *StatusMore) void {
    menu.usage_height = 0;
    menu.usage_rev +%= 1;
}

/// Returns the scope when the user clicked "Open full Usage" inside the popover.
pub fn take_open_usage_settings(menu: *StatusMore) ?UsageScope {
    const scope = menu.open_usage_settings;
    menu.open_usage_settings = null;
    return scope;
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
    const bar = try elements.open(ctx).begin_and_close(ctx, div().at(@src())
        .w(.{ .fixed = free + slot }).h(.{ .fixed = ctx.metrics.line }).justify_end());
    defer bar.end(ctx);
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
    const more_slot = try elements.open(ctx).begin_and_close(ctx, div().at(@src())
        .tag("more_slot").w(.{ .fixed = slot }).h(.{ .fixed = ctx.metrics.line })
        .justify_center().items_center());
    defer more_slot.end(ctx);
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
    const handle_tree = elements.open(ctx);
    var handle = div().with_id(id).hit(hit).selected(open).tag("status_more").semantic(.button)
        .accessible_label("More").w(.{ .fixed = width }).h(.{ .fixed = ctx.metrics.line })
        .justify_center();
    handle = if (tab) handle.items_end() else handle.items_center();
    const handle_box = try handle_tree.begin_and_close(ctx, handle);
    defer handle_box.end(ctx);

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
    {
        var tree = elements.open(ctx);
        defer tree.close();
        try tree.lower(ctx, div().at(@src())
            .h(.{ .fixed = if (tab) 2 * (half_line - MORE_DOTS_DROP * scale) else width })
            .items_center().child(elements.text("⋯").tag("more_dots")
            .text_color(if (lit) .text else .muted).icon(.more).icon_size(.medium)
            .whitespace_nowrap()));
    }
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
    "where it comes from (also /ymir-trust or ymir --trust DIR)";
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
    try draw_status_button(ctx, id, hit, "status_held_continue", label, width);
    if (hit.hovered) {
        var tip_buf: [HELD_TIP_BYTES_MAX]u8 = undefined;
        const tip = std.mem.print(&tip_buf, HELD_TIP, .{held.items}) catch held.items;
        try ymui.Tooltip.new(id).text(tip).side(.above).show(ctx);
    }
    try draw_gap(ctx, gap);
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
    try draw_status_button(ctx, id, hit, "status_trust", TRUST_LABEL, width);
    if (hit.hovered) {
        var buffer: [TRUST_TIP_BYTES_MAX]u8 = undefined;
        const folder = if (root.len > 0) root else "The working tree";
        const tip = std.mem.print(&buffer, TRUST_TIP, .{folder}) catch folder;
        try ymui.Tooltip.new(id).text(tip).side(.above).show(ctx);
    }
    try draw_gap(ctx, gap);
    return hit.fired();
}

/// The bordered small button of the status row (Trust, Continue).
fn draw_status_button(
    ctx: *Context,
    id: ymui.Id,
    hit: ymui.element.Interaction,
    tag: []const u8,
    label: []const u8,
    width: f32,
) Error!void {
    var tree = elements.open(ctx);
    defer tree.close();
    try tree.lower(ctx, div().with_id(id).hit(hit).tag(tag).semantic(.button)
        .accessible_label(label).w(.{ .fixed = width }).h(.{ .fixed = ctx.metrics.line })
        .justify_center().items_center().bg(if (hit.hovered) .hover else .input).border(.thin)
        .border_color(if (hit.hovered) .border_focus else .border).overlay_border()
        .rounded(.inner).child(elements.text(label).text_role(.small)
        .text_color(if (hit.hovered) .strong else .text).whitespace_nowrap()));
}

fn draw_gap(ctx: *Context, gap: f32) Error!void {
    var tree = elements.open(ctx);
    defer tree.close();
    try tree.lower(ctx, div().at(@src()).w(.{ .fixed = gap }));
}

const Tab = enum { skills, plugins, payload, usage };
/// The bar's height and its gap above the status row; the Skills list has the same gap
/// above the bar.
const BAR_HEIGHT = 30;
const BAR_GAP = 4;
const USAGE_SCOPE_LABELS = [_][]const u8{ "Session", "Project" };

/// Skills uses the session catalog. Plugins lists built-in integrations. Usage shows quick
/// session or project cost and token metrics.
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
    const labels = [_][]const u8{ skills, "Plugins", "Payload", "Usage" };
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
        const usable = tab == .plugins or tab == .usage or tab == .payload or
            (tab == .skills and availability == .ready);
        const hit = try ymui.element.interact(ctx, @src(), id, .{ .disabled = !usable });
        if (hit.fired()) {
            switch (tab) {
                .skills => {
                    menu.plugins_open = false;
                    menu.usage_open = false;
                    menu.payload_open = false;
                    if (picker.shown) picker.close() else picker.open();
                },
                .plugins => {
                    picker.close();
                    menu.usage_open = false;
                    menu.payload_open = false;
                    menu.plugins_open = !menu.plugins_open;
                },
                .usage => {
                    picker.close();
                    menu.plugins_open = false;
                    menu.payload_open = false;
                    menu.usage_open = !menu.usage_open;
                    if (menu.usage_open) {
                        menu.usage_fetch = .requested;
                        menu.invalidate_usage_layout();
                    }
                },
                .payload => {
                    picker.close();
                    menu.plugins_open = false;
                    menu.usage_open = false;
                    menu.payload_open = !menu.payload_open;
                    if (menu.payload_open) {
                        if (!menu.payload_ready) menu.payload_requested = true;
                        menu.invalidate_payload_layout();
                    }
                },
            }
            ctx.refresh(@src());
        }
        const selected = switch (tab) {
            .skills => picker.shown,
            .plugins => menu.plugins_open,
            .usage => menu.usage_open,
            .payload => menu.payload_open,
        };
        const hot = hit.hovered or hit.ring;
        const chip_box = try elements.open(ctx).begin_and_close(ctx, div().with_id(id).hit(hit)
            .selected(selected).disabled(!usable).tag("status_more_" ++ @tagName(tab))
            .semantic(.button).accessible_label(labels[i]).w(.{ .fixed = widths[i] })
            .h(.{ .fixed = 24 * scale }).justify_center().items_center()
            .bg(if (selected) .selection else if (hot) .hover else .none).rounded(.pill)
            .child(elements.text(labels[i]).text_role(.small)
            .text_color(if (!usable) .faint else if (hot or selected) .strong else .muted)
            .whitespace_nowrap()));
        if (!usable) try ymui.Tooltip.new(id)
            .text(switch (tab) {
                .skills => if (availability == .loading)
                    "Loading skills…"
                else
                    "No skills found for this project (Settings → Skills)",
                .plugins, .usage, .payload => unreachable,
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
        chip_box.end(ctx);
    }
    const bar_top = row.y - (BAR_HEIGHT + BAR_GAP) * scale;
    if (menu.plugins_open) {
        if (try menu.draw_plugins(ctx, row, x + width / 2, bar_top, scale)) {
            return .subscription;
        }
    }
    if (menu.usage_open) {
        try menu.draw_usage(ctx, row, x + width / 2, bar_top);
    }
    if (menu.payload_open) {
        try menu.draw_payload(ctx, row, x + width / 2, bar_top);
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
    const inset = ctx.metrics.gap(.menu_hover_inset);
    menu.list = try ymui.Overlay.new()
        .origin(.{
            .x = std.math.clamp(center_x - width / 2, row.x, row.x + (row.width - width)),
            .y = @max(0, bar_top - BAR_GAP * scale - height - 2 * inset),
        })
        .card(.{
            .tag = "status_plugins",
            .direction = .column,
            .width = .{ .fixed = width },
            .padding = .menu_hover_inset,
            .gap = .menu_row_gap,
            .fill = .surface,
            .border = .thin,
            .border_color = .border_focus,
            .radius = .card,
        })
        .begin(ctx, @src());
    defer ymui.Overlay.end(ctx);
    const id = try ctx.make_id(@src(), .none);
    const hit = try ymui.element.interact(ctx, @src(), id, .{});
    var tree = elements.open(ctx);
    defer tree.close();
    try tree.lower(ctx, div().with_id(id).hit(hit).tag("plugin_subscription").semantic(.button)
        .accessible_label(name).w(.grow).h(.{ .fixed = height }).px(.sm).items_center()
        .overflow_x_hidden().bg(if (hit.hovered or hit.ring) .hover else .none).rounded(.inner)
        .child(elements.text(name).whitespace_nowrap()));
    return hit.fired();
}

/// Anchored Usage popover above the More bar with Session/Project scope toggle, KPIs, top
/// models, and a button to open full Usage in Settings.
fn draw_usage(
    menu: *StatusMore,
    ctx: *Context,
    row: ymui.metrics.Rect,
    center_x: f32,
    bar_top: f32,
) Error!void {
    const Rule = ymui.components.Rule;
    const width = @min(row.width, ctx.metrics.line * 16);
    const est_height: f32 = if (menu.usage_drawn_rev == menu.usage_rev and menu.usage_height > 0)
        menu.usage_height
    else switch (menu.usage_fetch) {
        .ready => ctx.metrics.line *
            (11.5 + @as(f32, @floatFromInt(menu.usage_data.models_len)) * 2.2),
        .idle, .requested, .loading, .failed, .no_session => ctx.metrics.line * 5.5,
    };
    const x = std.math.clamp(center_x - width / 2, row.x, @max(row.x, row.x + row.width - width));
    const y = @max(0, bar_top - ctx.metrics.gap(.sm) - est_height);
    const card = try elements.open(ctx).begin_and_close(ctx, div().at(@src())
        .anchored().left(x).top(y).layer(.menu).popup_shadow().semantic(.group)
        .tag("status_usage").flex_col().w(.{ .fixed = width }).p(.md).gap(.sm)
        .bg(.surface).border(.thin).border_color(.border_focus).rounded(.card));
    defer card.end(ctx);
    menu.list = card.id;

    if (menu.usage_drawn_rev != menu.usage_rev) {
        menu.usage_drawn_rev = menu.usage_rev;
        ctx.refresh(@src());
    } else if (ctx.box_of(menu.list)) |solved| {
        if (solved.height > 0 and @abs(menu.usage_height - solved.height) > 0.5) {
            menu.usage_height = solved.height;
            ctx.refresh(@src());
        }
    } else ctx.refresh(@src());

    // Header: title + Session/Project segmented selector.
    {
        const hdr = try elements.open(ctx).begin_and_close(ctx, div().at(@src())
            .flex_row().w(.grow).items_center().gap(.sm));
        defer hdr.end(ctx);
        _ = try ymui.label(ctx, @src(), "Usage", .{ .role = .bold, .color = .strong });
        try ymui.spacer(ctx, @src(), .none);
        var selected: u32 = @backingInt(menu.usage_scope);
        if (try ymui.Segmented.new(&selected, &USAGE_SCOPE_LABELS)
            .tag("status_usage_scope")
            .accessible_label("Usage scope")
            .show(ctx, @src()))
        {
            const next_scope = std.enums.values(UsageScope)[selected];
            if (next_scope != menu.usage_scope) {
                menu.usage_scope = next_scope;
                menu.usage_fetch = .requested;
                menu.invalidate_usage_layout();
                ctx.refresh(@src());
            }
        }
    }

    try Rule.put_h(ctx, @src(), Rule.hairline(ctx));

    switch (menu.usage_fetch) {
        .idle, .requested, .loading => {
            _ = try ymui.label(ctx, @src(), "Reading usage…", .{
                .tag = "status_usage_loading",
                .role = .small,
                .color = .muted,
            });
        },
        .no_session => {
            _ = try ymui.label(ctx, @src(), "Open a session to see usage", .{
                .tag = "status_usage_no_session",
                .role = .small,
                .color = .muted,
            });
        },
        .failed => {
            _ = try ymui.label(ctx, @src(), menu.usage_error.get(), .{
                .tag = "status_usage_error",
                .role = .small,
                .color = .danger,
            });
        },
        .ready => {
            const d = menu.usage_data;
            var a: [format.TEXT_MAX]u8 = undefined;
            var b: [format.TEXT_MAX]u8 = undefined;
            var c: [format.TEXT_MAX]u8 = undefined;
            var note: Text(160) = .{};

            // Cost KPI
            try draw_usage_kv(
                ctx,
                @src(),
                "Total cost",
                format.money(&a, d.cost_total),
                "status_usage_cost",
                .strong,
            );
            note.print("Reported {s} · Estimated {s}", .{
                format.money(&a, d.cost_reported),
                format.money(&b, d.cost_estimated),
            });
            _ = try ymui.label(ctx, @src(), note.get(), .{ .role = .small, .color = .muted });

            // Tokens KPI
            try draw_usage_kv(
                ctx,
                @src(),
                "Tokens",
                format.tokens(&a, d.total_tokens),
                "status_usage_tokens",
                .strong,
            );
            const cached = d.cache_read_tokens + d.cache_write_tokens;
            note.print("In {s} · Out {s} · Cached {s}", .{
                format.tokens(&a, d.input_tokens),
                format.tokens(&b, d.output_tokens),
                format.tokens(&c, cached),
            });
            _ = try ymui.label(ctx, @src(), note.get(), .{ .role = .small, .color = .muted });

            // Cache savings KPI
            note.print("{s} saved", .{format.money(&a, d.cache_savings)});
            try draw_usage_kv(
                ctx,
                @src(),
                "Cache savings",
                note.get(),
                "status_usage_savings",
                if (d.cache_savings > 0) .success else .muted,
            );
            if (menu.usage_scope == .project) {
                note.print("{d} model calls · {d} sessions", .{ d.model_calls, d.sessions_count });
            } else {
                note.print("{d} model calls", .{d.model_calls});
            }
            _ = try ymui.label(ctx, @src(), note.get(), .{ .role = .small, .color = .muted });

            if (d.models_len > 0) {
                try Rule.put_h(ctx, @src(), Rule.hairline(ctx));
                _ = try ymui.label(ctx, @src(), "Top models", .{
                    .role = .small,
                    .color = .muted,
                });
                const top_cost = d.models[0].cost_usd;
                const top_tokens: f64 = @floatFromInt(d.models[0].total_tokens);
                for (d.models[0..d.models_len], 0..) |model, at| {
                    var tag_buf: Text(32) = .{};
                    tag_buf.print("status_usage_model_{d}", .{at});
                    var val_buf: Text(64) = .{};
                    val_buf.print("{s} · {s}", .{
                        format.money(&a, model.cost_usd),
                        format.tokens(&b, model.total_tokens),
                    });
                    const key: ymui.id.Key = .{ .number = at };
                    const item_col = try elements.open(ctx).begin_and_close(ctx, div().at(@src())
                        .key(at).tag(tag_buf.get()).flex_col().w(.grow).gap(.xs));
                    {
                        var row_tree = elements.open(ctx);
                        const item_row = try row_tree.begin_and_close(
                            ctx,
                            div().at(@src()).key(at).flex_row().w(.grow).items_center().gap(.sm),
                        );
                        defer item_row.end(ctx);
                        _ = try ymui.label(ctx, @src(), model.name.get(), .{
                            .key = key,
                            .role = .small,
                            .color = .text,
                            .wrap = .none,
                        });
                        try ymui.spacer(ctx, @src(), key);
                        _ = try ymui.label(ctx, @src(), val_buf.get(), .{
                            .key = key,
                            .role = .small,
                            .color = .muted,
                            .wrap = .none,
                        });
                    }
                    const share: f64 = if (top_cost > 0)
                        model.cost_usd / top_cost
                    else if (top_tokens > 0)
                        @as(f64, @floatFromInt(model.total_tokens)) / top_tokens
                    else
                        0;
                    try ymui.progress_bar(ctx, @src(), @floatCast(std.math.clamp(share, 0, 1)), .{
                        .key = key,
                        .tone = .accent,
                    });
                    item_col.end(ctx);
                }
            } else if (d.model_calls == 0) {
                _ = try ymui.label(ctx, @src(), "No model calls yet", .{
                    .tag = "status_usage_empty",
                    .role = .small,
                    .color = .muted,
                });
            }
        },
    }

    try Rule.put_h(ctx, @src(), Rule.hairline(ctx));
    if (try ymui.Button.wide(ctx, @src(), "Open full Usage", .{
        .tag = "status_usage_open_settings",
        .variant = .secondary,
    })) {
        menu.open_usage_settings = menu.usage_scope;
        ctx.refresh(@src());
    }
}

/// Anchored Payload inspector popover above the More bar showing the last request payload.
fn draw_payload(
    menu: *StatusMore,
    ctx: *Context,
    row: ymui.metrics.Rect,
    center_x: f32,
    bar_top: f32,
) Error!void {
    const Rule = ymui.components.Rule;
    const width = @min(row.width, ctx.metrics.line * 18);
    const est_height: f32 = if (menu.payload_drawn_rev == menu.payload_rev and
        menu.payload_height > 0)
        menu.payload_height
    else if (menu.payload_ready)
        ctx.metrics.line * (7.5 + @as(f32, @floatFromInt(menu.payload_data.segments_len)) * 1.8)
    else
        ctx.metrics.line * 4.5;
    const x = std.math.clamp(center_x - width / 2, row.x, @max(row.x, row.x + row.width - width));
    const y = @max(0, bar_top - ctx.metrics.gap(.sm) - est_height);
    const card = try elements.open(ctx).begin_and_close(ctx, div().at(@src())
        .anchored().left(x).top(y).layer(.menu).popup_shadow().semantic(.group)
        .tag("status_payload").flex_col().w(.{ .fixed = width }).p(.md).gap(.sm)
        .bg(.surface).border(.thin).border_color(.border_focus).rounded(.card));
    defer card.end(ctx);
    menu.list = card.id;

    if (menu.payload_drawn_rev != menu.payload_rev) {
        menu.payload_drawn_rev = menu.payload_rev;
        ctx.refresh(@src());
    } else if (ctx.box_of(menu.list)) |solved| {
        if (solved.height > 0 and @abs(menu.payload_height - solved.height) > 0.5) {
            menu.payload_height = solved.height;
            ctx.refresh(@src());
        }
    } else ctx.refresh(@src());

    {
        const hdr = try elements.open(ctx).begin_and_close(ctx, div().at(@src())
            .flex_row().w(.grow).items_center().gap(.sm));
        defer hdr.end(ctx);
        _ = try ymui.label(ctx, @src(), "Last request payload", .{
            .role = .bold,
            .color = .strong,
        });
        if (menu.payload_ready and menu.payload_data.raw_preview.len > 0) {
            _ = try ymui.Clipboard.draw(ctx, @src(), menu.payload_data.raw_preview.get(), .{
                .tag = "status_payload_copy",
                .look = .plain_icon,
                .icon_size = .small,
                .tooltip_text = "Copy payload",
                .tooltip_options = .{ .side = .above },
                .feedback = .beside_before,
            });
        }
    }

    try Rule.put_h(ctx, @src(), Rule.hairline(ctx));

    if (!menu.payload_ready) {
        _ = try ymui.label(ctx, @src(), "No request payload recorded yet", .{
            .tag = "status_payload_empty",
            .role = .small,
            .color = .muted,
        });
        return;
    }

    const d = menu.payload_data;
    var a: [format.TEXT_MAX]u8 = undefined;
    var meta: Text(160) = .{};
    if (d.model.len > 0) {
        if (d.provider.len > 0) {
            meta.print("{s} · {s}", .{ d.provider.get(), d.model.get() });
        } else {
            meta.set(d.model.get());
        }
        _ = try ymui.label(ctx, @src(), meta.get(), .{
            .tag = "status_payload_model",
            .role = .small,
            .color = .muted,
            .wrap = .none,
        });
    }
    var bytes_buf: Text(48) = .{};
    format_payload_bytes(&bytes_buf, d.total_bytes);
    if (d.total_tokens > 0) {
        meta.print("{s} · {s} tokens", .{ bytes_buf.get(), format.tokens(&a, d.total_tokens) });
    } else {
        meta.set(bytes_buf.get());
    }
    try draw_usage_kv(ctx, @src(), "Size", meta.get(), "status_payload_size", .strong);

    if (d.segments_len > 0) {
        try Rule.put_h(ctx, @src(), Rule.hairline(ctx));
        for (d.segments[0..d.segments_len], 0..) |seg, at| {
            var tag_buf: Text(32) = .{};
            tag_buf.print("status_payload_seg_{d}", .{at});
            var seg_bytes: Text(48) = .{};
            format_payload_bytes(&seg_bytes, seg.bytes);
            var val_buf: Text(64) = .{};
            if (seg.tokens > 0) {
                val_buf.print("{s} · {s}", .{ seg_bytes.get(), format.tokens(&a, seg.tokens) });
            } else {
                val_buf.set(seg_bytes.get());
            }
            const key: ymui.id.Key = .{ .number = at };
            const row_box = try elements.open(ctx).begin_and_close(ctx, div().at(@src())
                .key(at).tag(tag_buf.get()).flex_col().w(.grow).gap(.xs));
            {
                const top = try elements.open(ctx).begin_and_close(ctx, div().at(@src())
                    .key(at).flex_row().w(.grow).items_center().gap(.sm));
                defer top.end(ctx);
                _ = try ymui.label(ctx, @src(), seg.label.get(), .{
                    .key = key,
                    .role = .small,
                    .color = .text,
                    .wrap = .none,
                });
                try ymui.spacer(ctx, @src(), key);
                _ = try ymui.label(ctx, @src(), val_buf.get(), .{
                    .key = key,
                    .role = .small,
                    .color = .muted,
                    .wrap = .none,
                });
            }
            if (seg.preview.len > 0) {
                _ = try ymui.label(ctx, @src(), seg.preview.get(), .{
                    .key = key,
                    .role = .mono,
                    .color = .faint,
                    .wrap = .none,
                });
            }
            row_box.end(ctx);
        }
    } else if (d.raw_preview.len > 0) {
        try Rule.put_h(ctx, @src(), Rule.hairline(ctx));
        _ = try ymui.label(ctx, @src(), d.raw_preview.get(), .{
            .tag = "status_payload_raw",
            .role = .mono,
            .color = .muted,
        });
    }
}

fn format_payload_bytes(out: *Text(48), bytes: u64) void {
    if (bytes >= 1024 * 1024) {
        out.print("{d:.1} MB", .{@as(f64, @floatFromInt(bytes)) / (1024.0 * 1024.0)});
    } else if (bytes >= 1024) {
        out.print("{d:.1} KB", .{@as(f64, @floatFromInt(bytes)) / 1024.0});
    } else {
        out.print("{d} B", .{bytes});
    }
}

fn draw_usage_kv(
    ctx: *Context,
    comptime src: std.lang.SourceLocation,
    title: []const u8,
    value: []const u8,
    value_tag: []const u8,
    value_color: ymui.command.ColorToken,
) Error!void {
    const kv = try elements.open(ctx).begin_and_close(ctx, div().at(src)
        .flex_row().w(.grow).items_center().gap(.sm));
    defer kv.end(ctx);
    _ = try ymui.label(ctx, @src(), title, .{ .role = .small, .color = .muted });
    try ymui.spacer(ctx, @src(), .none);
    _ = try ymui.label(ctx, @src(), value, .{
        .tag = value_tag,
        .role = .bold,
        .color = value_color,
    });
}
