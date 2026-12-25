//! Tab strips the user orders (the center's subagents and /btw, the right panel's tabs): drag and
//! drop, Pin, Move to start or end. A strip shows its pinned tabs first, then the others, each
//! group in the order last left. The order is kept per session (State.tab_orders) as the ids in
//! it, "*id" for a pinned one. Tabs never placed come after those, in their own order.

const titan = @import("titan");
const Sizes = @import("../../pages/diff/diff_view.zig").Sizes;

const std = @import("std");
const state_file = @import("../../state/state.zig");

const Allocator = std.mem.Allocator;
const State = state_file.State;
const StringList = state_file.StringList;
const assert = std.debug.assert;

/// Strips times sessions kept: past it, the oldest entry goes.
pub const TAB_ORDERS_MAX = 300;
const PIN_MARK = "*";

pub const Tab = struct {
    id: []const u8,
    pinned: bool,
};

/// ids (a strip's tabs in their own order) as the user left them in saved (a tab_orders list).
/// The ids are slices of ids; the caller frees the result.
pub fn sorted(
    gpa: Allocator,
    ids: []const []const u8,
    saved: []const []const u8,
) Allocator.Error![]Tab {
    var out: std.ArrayList(Tab) = try .initCapacity(gpa, ids.len);
    errdefer out.deinit(gpa);
    // The pinned ones, then the others.
    for ([_]bool{ true, false }) |pinned_pass| {
        for (saved) |entry| {
            const pinned = std.mem.startsWith(u8, entry, PIN_MARK);
            if (pinned != pinned_pass) continue;
            const id = if (pinned) entry[PIN_MARK.len..] else entry;
            const index = index_of(ids, id) orelse continue;
            if (placed(out.items, id)) continue;
            out.appendAssumeCapacity(.{ .id = ids[index], .pinned = pinned });
        }
    }
    for (ids) |id| {
        if (!placed(out.items, id)) out.appendAssumeCapacity(.{ .id = id, .pinned = false });
    }
    return out.toOwnedSlice(gpa);
}

fn index_of(ids: []const []const u8, id: []const u8) ?usize {
    for (ids, 0..) |item, index| {
        if (std.mem.eql(u8, item, id)) return index;
    }
    return null;
}

fn placed(tabs: []const Tab, id: []const u8) bool {
    for (tabs) |tab| {
        if (std.mem.eql(u8, tab.id, id)) return true;
    }
    return false;
}

const Range = struct { low: usize, high: usize };

/// The places tab index may go to: its group (the pinned ones, or the others).
fn group(tabs: []const Tab, index: usize) Range {
    var pinned_count: usize = 0;
    for (tabs) |tab| {
        if (tab.pinned) pinned_count += 1;
    }
    if (tabs[index].pinned) return .{ .low = 0, .high = pinned_count };
    return .{ .low = pinned_count, .high = tabs.len };
}

/// Puts tab from before tab to (tabs.len: at the end), kept in its group. False: it stays.
pub fn move(tabs: []Tab, from: u32, to: u32) bool {
    if (from >= tabs.len) return false;
    const range = group(tabs, from);
    var dest = std.math.clamp(to, range.low, range.high);
    // It leaves its place first.
    if (dest > from) dest -= 1;
    if (dest == from) return false;
    const tab = tabs[from];
    if (dest < from) {
        @memmove(tabs[dest + 1 .. from + 1], tabs[dest..from]);
    } else {
        @memmove(tabs[from..dest], tabs[from + 1 .. dest + 1]);
    }
    tabs[dest] = tab;
    return true;
}

/// Pins tab index (it goes to the end of the pinned ones) or unpins it (to the start of the
/// others).
pub fn pin(tabs: []Tab, index: u32, on: bool) void {
    if (index >= tabs.len or tabs[index].pinned == on) return;
    tabs[index].pinned = on;
    // The groups were apart: a stable sort by group puts it after the pinned ones, or first of
    // the others.
    var at: usize = index;
    if (on) {
        while (at > 0 and !tabs[at - 1].pinned) : (at -= 1) {
            std.mem.swap(Tab, &tabs[at], &tabs[at - 1]);
        }
    } else {
        while (at + 1 < tabs.len and tabs[at + 1].pinned) : (at += 1) {
            std.mem.swap(Tab, &tabs[at], &tabs[at + 1]);
        }
    }
}

/// Records tabs as the order of strip key ("<strip>|<session file>"). False: it was that already.
pub fn order_set(
    gpa: Allocator,
    state: *State,
    key: []const u8,
    tabs: []const Tab,
) Allocator.Error!bool {
    if (state.tab_orders.getPtr(key)) |old| {
        if (same(old.items, tabs)) return false;
    }
    var list: StringList = try .initCapacity(gpa, tabs.len);
    errdefer state_file.free_list(gpa, &list);
    for (tabs) |tab| {
        const mark = if (tab.pinned) PIN_MARK else "";
        list.appendAssumeCapacity(try std.mem.concat(gpa, u8, &.{ mark, tab.id }));
    }
    if (state.tab_orders.getPtr(key)) |old| {
        state_file.free_list(gpa, old);
        old.* = list;
        return true;
    }
    try state.tab_orders.ensureUnusedCapacity(gpa, 1);
    const owned_key = try gpa.dupe(u8, key);
    errdefer comptime unreachable;
    if (state.tab_orders.count() >= TAB_ORDERS_MAX) {
        // The map keeps the order of insertion: the first entry is the oldest.
        const evicted_key = state.tab_orders.keys()[0];
        var evicted = state.tab_orders.values()[0];
        state.tab_orders.orderedRemoveAt(0);
        state_file.free_list(gpa, &evicted);
        gpa.free(evicted_key);
    }
    state.tab_orders.putAssumeCapacityNoClobber(owned_key, list);
    assert(state.tab_orders.count() <= TAB_ORDERS_MAX);
    return true;
}

fn same(saved: []const []const u8, tabs: []const Tab) bool {
    if (saved.len != tabs.len) return false;
    for (saved, tabs) |entry, tab| {
        const pinned = std.mem.startsWith(u8, entry, PIN_MARK);
        if (pinned != tab.pinned) return false;
        const id = if (pinned) entry[PIN_MARK.len..] else entry;
        if (!std.mem.eql(u8, id, tab.id)) return false;
    }
    return true;
}

/// Horizontal scroll state and pure geometry helpers for an overflowing tab strip.
pub const StripScroll = struct {
    offset: f32 = 0,
    last_active: ?u32 = null,
    last_count: u32 = 0,

    pub fn clamp(offset: f32, content_width: f32, viewport_width: f32) f32 {
        const max_offset = @max(@as(f32, 0), content_width - viewport_width);
        return std.math.clamp(offset, 0, max_offset);
    }

    /// Converts a mouse wheel event `(dx, dy)` into horizontal strip scroll delta.
    /// Positive delta advances the viewport toward the right (moving tabs left).
    pub fn wheel_step(dx: f32, dy: f32, reverse: bool) f32 {
        const raw = if (@abs(dx) > @abs(dy)) dx else -dy;
        return if (reverse) -raw else raw;
    }

    /// Scrolls right to reveal the next tab whose right edge extends past the viewport.
    pub fn step_next(
        starts: []const f32,
        widths: []const f32,
        content_width: f32,
        viewport_width: f32,
        offset: f32,
    ) f32 {
        assert(starts.len == widths.len);
        const right_edge = offset + viewport_width;
        for (starts, widths) |start, width| {
            const end = start + width;
            if (end > right_edge + 0.5) {
                return clamp(end - viewport_width, content_width, viewport_width);
            }
        }
        return clamp(content_width - viewport_width, content_width, viewport_width);
    }

    /// Scrolls left to reveal the previous tab whose left edge lies before the viewport.
    pub fn step_prev(
        starts: []const f32,
        widths: []const f32,
        content_width: f32,
        viewport_width: f32,
        offset: f32,
    ) f32 {
        assert(starts.len == widths.len);
        var i: usize = starts.len;
        while (i > 0) {
            i -= 1;
            if (starts[i] < offset - 0.5) {
                return clamp(starts[i], content_width, viewport_width);
            }
        }
        return 0;
    }

    /// Scrolls minimally so the tab at `index` is wholly visible within
    /// `[offset, offset + viewport]`.
    pub fn reveal(
        starts: []const f32,
        widths: []const f32,
        content_width: f32,
        viewport_width: f32,
        offset: f32,
        index: usize,
    ) f32 {
        assert(starts.len == widths.len);
        if (index >= starts.len) return clamp(offset, content_width, viewport_width);
        const start = starts[index];
        const end = start + widths[index];
        if (start < offset) return clamp(start, content_width, viewport_width);
        if (end > offset + viewport_width) {
            return clamp(end - viewport_width, content_width, viewport_width);
        }
        return clamp(offset, content_width, viewport_width);
    }
};

/// Utility surfaces that can dock into the Targino Center Tabs Bar alongside the active session.
pub const UtilityTab = enum(u8) {
    settings,
    usage,
    profiler,
    workflows,

    pub fn label(tab: UtilityTab) []const u8 {
        return switch (tab) {
            .settings => "Settings",
            .usage => "Usage",
            .profiler => "Profiler",
            .workflows => "Workflows",
        };
    }

    pub fn icon(tab: UtilityTab) titan.command.Icon {
        return switch (tab) {
            .settings => .oct_gear,
            .usage => .chart_no_axes_column,
            .profiler => .timer,
            .workflows => .layers_2,
        };
    }

    pub fn tag(tab: UtilityTab) []const u8 {
        return switch (tab) {
            .settings => "center_tab_settings",
            .usage => "center_tab_usage",
            .profiler => "center_tab_profiler",
            .workflows => "center_tab_workflows",
        };
    }

    pub fn close_tag(tab: UtilityTab) []const u8 {
        return switch (tab) {
            .settings => "center_tab_close_settings",
            .usage => "center_tab_close_usage",
            .profiler => "center_tab_close_profiler",
            .workflows => "center_tab_close_workflows",
        };
    }
};

pub const UtilityTabSet = std.EnumSet(UtilityTab);

/// State of `#centerTabsBar`: stays hidden (height 0) when only a single session tab is open.
pub const CenterTabState = struct {
    open: UtilityTabSet = .empty,
    /// Active utility tab; null means the active session tab is focused.
    active: ?UtilityTab = null,

    pub fn visible(self: *const CenterTabState) bool {
        return self.open.count() > 0;
    }

    pub fn height(self: *const CenterTabState, ctx: *const titan.Context) f32 {
        if (!self.visible()) return 0;
        return ctx.metrics.px(32, 1);
    }

    pub fn open_tab(self: *CenterTabState, tab: UtilityTab) void {
        self.open.insert(tab);
        self.active = tab;
    }

    pub fn close_tab(self: *CenterTabState, tab: UtilityTab) void {
        self.open.remove(tab);
        if (self.active == tab) {
            var it = self.open.iterator();
            self.active = it.next();
        }
    }
};

pub const CenterTabAction = union(enum) {
    none,
    select_session,
    select_utility: UtilityTab,
    close_utility: UtilityTab,
    pop_to_modal: UtilityTab,
};

/// Draws the Targino `#centerTabsBar` matching Workbench v2 (32px strip with active session tab,
/// open utility tabs with `×` close buttons, and modal/tab pop button). Hidden when zero utility
/// tabs are open so a single session shows zero redundant chrome.
pub fn draw_center_tabs(
    ctx: *titan.Context,
    session_title: []const u8,
    state: *const CenterTabState,
) titan.context.Error!CenterTabAction {
    if (!state.visible()) return .none;
    var action: CenterTabAction = .none;
    const pixels = ctx.metrics.unit == .pixel;
    const tokens = titan.themes.tokens_of(&ctx.options.theme);
    const bar_h = state.height(ctx);
    const tab_h = ctx.metrics.px(26, 1);
    const bar_id = try ctx.make_id(@src(), .none);
    const bar_w = if (ctx.box_of(bar_id)) |b| b.width else ctx.metrics.size.width;
    const last_bar_w = try ctx.state(f32, bar_id, 0, -1);
    if (last_bar_w.* != bar_w) {
        last_bar_w.* = bar_w;
        ctx.refresh(@src());
    }
    const bar_pad_x: f32 = @floatFromInt(ctx.metrics.space(.md) * 2);
    const bar_gap = ctx.metrics.gap(.sm);
    const tab_pad_x: f32 = @floatFromInt(ctx.metrics.space(.md) * 2);
    const tab_gap = ctx.metrics.gap(.toolbar_pad);
    const icon_w = ctx.metrics.px(14, 1);
    const close_side = ctx.metrics.px(16, 1);
    var util_w: f32 = 0;
    var util_it = state.open.iterator();
    while (util_it.next()) |tab| {
        util_w += tab_pad_x + icon_w + tab_gap + ctx.text_size(.small, tab.label()).width +
            tab_gap + close_side + bar_gap;
    }
    const pop_w: f32 = if (state.active != null)
        ctx.metrics.px(titan.IconButton.DEFAULT_SIDE, 1) + bar_gap * 2
    else
        bar_gap;
    const cap_tab_w = ctx.metrics.px(200, 24);
    const min_tab_w = ctx.metrics.px(64, 8);
    const avail_tab_w = @max(min_tab_w, bar_w - bar_pad_x - util_w - pop_w);
    const session_max_w = @min(cap_tab_w, avail_tab_w);

    var tree = titan.elements.open(ctx);
    defer tree.close();
    var bar_el = titan.elements.div().with_id(bar_id).tag("center_tabs_bar").flex_row()
        .w(.grow).h(.{ .fixed = bar_h }).px(.md).pt(if (pixels) .sm else .none)
        .gap(.sm).items_end().overflow_x_hidden().bg(.background);
    if (pixels) {
        bar_el = bar_el.fill_override(tokens.bg)
            .border(.thin).border_color(.border_variant).border_override(tokens.border_soft)
            .overlay_border()
            .border_sides(.{ .bottom = true, .top = false, .left = false, .right = false });
    }
    var bar = try tree.begin(ctx, bar_el);
    defer bar.end(ctx);

    const chat_active = state.active == null;
    const chat_label = if (session_title.len > 0) session_title else "Main";
    {
        const id = try ctx.make_id(@src(), .none);
        const hit = try titan.element.interact(ctx, @src(), id, .{ .tab = null });
        if (hit.fired()) action = .select_session;
        const label_room = @max(@as(f32, 0), session_max_w - tab_pad_x - icon_w - tab_gap);
        var label_buf: [titan.components.CutLabel.LINE_BYTES_MAX]u8 = undefined;
        const cut = titan.components.CutLabel.cut_end(
            ctx,
            .small,
            chat_label,
            label_room,
            &label_buf,
        );
        var tab_el = titan.elements.div().with_id(id).hit(hit).tag("center_tab_session")
            .semantic(.tab).accessible_label(chat_label).flex_row()
            .h(.{ .fixed = tab_h }).max_w(session_max_w).overflow_x_hidden()
            .px(.md).gap(.toolbar_pad).items_center()
            .rounded(if (pixels) .group else .none)
            .bg(if (chat_active) .tab_active else if (hit.hovered) .hover else .none)
            .child(titan.components.Icon.new(.message_square).icon_size(.small)
                .text_color(if (chat_active or hit.hovered) .strong else .muted))
            .child(titan.elements.text(cut.text).text_role(.small)
            .text_color(if (chat_active or hit.hovered) .strong else .muted).whitespace_nowrap());
        if (pixels and chat_active) {
            tab_el = tab_el.fill_override(tokens.canvas)
                .border(.thin).border_color(.border_variant).border_override(tokens.border_soft)
                .border_sides(.{ .top = true, .left = true, .right = true, .bottom = false });
        }
        try bar.lower(ctx, tab_el);
        if (cut.cut) {
            try titan.Tooltip.new(id).text(chat_label).side(.below).show(ctx);
        }
    }

    var it = state.open.iterator();
    while (it.next()) |tab| {
        const key: titan.Key = .{ .number = @backingInt(tab) };
        const is_active = state.active == tab;
        const close_id = try ctx.make_id(@src(), key);
        const close_hit = try titan.element.interact(ctx, @src(), close_id, .{ .tab = null });
        const tab_id = try ctx.make_id(@src(), key);
        const tab_hit = try titan.element.interact(ctx, @src(), tab_id, .{ .tab = null });
        if (close_hit.fired()) {
            action = .{ .close_utility = tab };
        } else if (tab_hit.fired()) {
            action = .{ .select_utility = tab };
        }
        const ink: titan.command.ColorToken = if (is_active or tab_hit.hovered) .strong else .muted;
        var tab_el = titan.elements.div().with_id(tab_id).hit(tab_hit).tag(tab.tag())
            .semantic(.tab).accessible_label(tab.label()).flex_row()
            .h(.{ .fixed = tab_h }).px(.md).gap(.toolbar_pad).items_center()
            .rounded(if (pixels) .group else .none)
            .bg(if (is_active) .tab_active else if (tab_hit.hovered) .hover else .none)
            .child(titan.components.Icon.new(tab.icon()).icon_size(.small).text_color(ink))
            .child(titan.elements.text(tab.label()).text_role(.small).text_color(ink)
                .whitespace_nowrap())
            .child(titan.elements.div().with_id(close_id).hit(close_hit).tag(tab.close_tag())
            .semantic(.button).accessible_label("Close tab")
            .w(.{ .fixed = close_side }).h(.{ .fixed = close_side })
            .justify_center().items_center().rounded(.field)
            .bg(if (close_hit.hovered) .hover else .none)
            .child(titan.components.Icon.new(.close).icon_size(.small)
            .text_color(if (close_hit.hovered) .strong else .faint_text)));
        if (pixels and is_active) {
            tab_el = tab_el.fill_override(tokens.canvas)
                .border(.thin).border_color(.border_variant).border_override(tokens.border_soft)
                .border_sides(.{ .top = true, .left = true, .right = true, .bottom = false });
        }
        try bar.lower(ctx, tab_el);
    }

    try bar.lower(ctx, titan.elements.div().flex_1());
    if (state.active) |active_tab| {
        if (try titan.IconButton.button(ctx, @src(), .collapse_all, .{
            .tag = "center_tab_pop_modal",
            .tooltip_text = "Pop into modal",
            .accessible_label = "Pop into modal",
        })) {
            action = .{ .pop_to_modal = active_tab };
        }
    }
    return action;
}

pub fn draw(ctx: *titan.context.Context, sizes: Sizes) titan.context.Error!void {
    var strip = sizes;
    try titan.elements.mount(ctx, Sizes, &strip, render);
}

fn render(
    sizes: *Sizes,
    _: *titan.elements.Window,
    _: *titan.elements.Cx(Sizes),
) titan.elements.Element {
    const div = titan.elements.div;
    const pad: titan.elements.Sizing = .{ .fixed = sizes.tab_pad };
    return div().tag("center_tabs").flex_row().w(.grow).h(.{ .fixed = sizes.strip }).bg(.tab_bar)
        .items_center().gap(.sm)
        .child(div().tag("main_tab").flex_row().h(.{ .fixed = sizes.tab_height }).bg(.tab_active)
            .rounded(.round).items_center()
            .child(div().w(pad))
            .child(titan.elements.text("Main").text_role(.small).whitespace_nowrap())
            .child(div().w(pad)))
        .child(titan.components.Icon.new(.plus).icon_size(.normal).text_color(.muted));
}
