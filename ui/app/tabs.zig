//! Tab strips the user orders (the center's workers and /btw, the right panel's tabs): drag and
//! drop, Pin, Move to start or end. A strip shows its pinned tabs first, then the others, each
//! group in the order last left. The order is kept per session (State.tab_orders) as the ids in
//! it, "*id" for a pinned one. Tabs never placed come after those, in their own order.

const ymui = @import("ymui");
const Sizes = @import("diff_view.zig").Sizes;

const std = @import("std");
const state_file = @import("state.zig");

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

/// Draw the center strip at the same height as the other split.
pub fn draw(ctx: *ymui.context.Context, sizes: Sizes) ymui.context.Error!void {
    _ = try ymui.row_begin(ctx, @src(), .{
        .tag = "center_tabs",
        .width = .grow,
        .height = .{ .fixed = sizes.strip },
        .fill = .tab_bar,
        .align_y = .center,
        .gap = .sm,
    });
    _ = try ymui.row_begin(ctx, @src(), .{
        .tag = "main_tab",
        .height = .{ .fixed = sizes.tab_height },
        .fill = .tab_active,
        .radius = .round,
        .align_y = .center,
    });
    _ = try ymui.box_begin(ctx, @src(), .{ .width = .{ .fixed = sizes.tab_pad } });
    ymui.box_end(ctx);
    _ = try ymui.label(ctx, @src(), "Main", .{ .role = .small, .wrap = .none });
    _ = try ymui.box_begin(ctx, @src(), .{ .width = .{ .fixed = sizes.tab_pad } });
    ymui.box_end(ctx);
    ymui.row_end(ctx);
    const icon: ymui.command.Icon = .plus;
    _ = try ymui.label(ctx, @src(), icon.glyph(), .{ .icon = icon, .color = .muted });
    ymui.row_end(ctx);
}
