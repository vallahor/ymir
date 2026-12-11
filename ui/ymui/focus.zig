//! Tab stops, groups and traps, and the focus ring after Tab only. An element that Tab may
//! focus adds itself as a stop in each frame, in declaration order. At the end of the frame an
//! unused Tab or Shift+Tab moves the focus to the next or the previous stop; groups order a part
//! of the page, and a trap group (a modal) keeps Tab inside it while it is drawn. The focus is an
//! element id, so it stays from frame to frame; a focused stop that is not drawn any more gives
//! the focus back to what held it before a trap took it.
//!
//! The ring shows only while the focus came from the keyboard: a pointer press hides it.

const std = @import("std");
const Id = @import("id.zig").Id;

const assert = std.debug.assert;

/// Groups nest at most this deep; deeper groups share the last level.
pub const group_depth_max = 4;

pub const TabKind = enum(u8) {
    /// Enter and Space activate it, as a click does.
    stop,
    /// A text field: Tab reaches it and leaves it; Enter and Space stay the field's.
    field,
};

pub const TabStop = struct {
    id: Id,
    /// The indices of its groups, outer first, then its own index.
    path: [group_depth_max]u16,
    depth: u8,
    /// The trap (a modal's group) that holds the stop; 0 for none.
    trap: u16,
};

/// A key that the tab order uses when no element took it.
pub const TabKey = enum(u8) { tab, shift_tab, escape };

pub const Error = error{ElementsFull};

pub const Tabs = struct {
    stops: std.ArrayList(TabStop),
    /// Scratch for the order of one Tab.
    order: std.ArrayList(TabStop),
    path: [group_depth_max]u16 = @splat(0),
    traps: [group_depth_max]u16 = @splat(0),
    depth: u8 = 0,
    /// The traps of this frame; the last one is on top.
    trap_count: u16 = 0,
    /// The focus came from the keyboard and no pointer press came since: the ring shows.
    visible: bool = false,
    /// The focused stop at the end of the last frame, or none.
    held: Id = .none,
    /// What had the focus before a trap took it.
    restore: Id = .none,

    pub fn init(gpa: std.mem.Allocator, stops_max: u32) error{OutOfMemory}!Tabs {
        var stops: std.ArrayList(TabStop) = try .initCapacity(gpa, stops_max);
        errdefer stops.deinit(gpa);
        const order: std.ArrayList(TabStop) = try .initCapacity(gpa, stops_max);
        return .{ .stops = stops, .order = order };
    }

    pub fn deinit(tabs: *Tabs, gpa: std.mem.Allocator) void {
        tabs.order.deinit(gpa);
        tabs.stops.deinit(gpa);
        tabs.* = undefined;
    }

    pub fn begin_frame(tabs: *Tabs) void {
        tabs.stops.clearRetainingCapacity();
        tabs.path = @splat(0);
        tabs.traps = @splat(0);
        tabs.depth = 0;
        tabs.trap_count = 0;
    }

    /// Adds `id` as a stop: `index` orders it in its group, then the declaration order.
    pub fn add(tabs: *Tabs, id: Id, index: u16) Error!void {
        assert(id != .none);
        if (tabs.stops.items.len >= tabs.stops.capacity) return error.ElementsFull;
        var stop: TabStop = .{ .id = id, .path = tabs.path, .depth = tabs.depth + 1, .trap = 0 };
        const level = @min(tabs.depth, group_depth_max - 1);
        stop.path[level] = index;
        stop.depth = @min(stop.depth, group_depth_max);
        if (tabs.depth > 0) stop.trap = tabs.traps[tabs.depth - 1];
        tabs.stops.appendAssumeCapacity(stop);
    }

    /// A group of stops in the place of `index` in the order around it. A trap keeps Tab in it.
    pub fn group_begin(tabs: *Tabs, index: u16, trap: bool) void {
        const level = @min(tabs.depth, group_depth_max - 1);
        tabs.path[level] = index;
        var outer: u16 = if (tabs.depth > 0) tabs.traps[tabs.depth - 1] else 0;
        if (trap) {
            tabs.trap_count += 1;
            outer = tabs.trap_count;
        }
        tabs.traps[level] = outer;
        if (tabs.depth < group_depth_max - 1) tabs.depth += 1;
    }

    pub fn group_end(tabs: *Tabs) void {
        if (tabs.depth > 0) tabs.depth -= 1;
    }

    pub fn holds(tabs: *const Tabs, id: Id) bool {
        return find(tabs.stops.items, id) != null;
    }

    /// End of frame, before the keys: a focused stop that was not drawn gives the focus back
    /// to what held it before a trap.
    pub fn drop_missing(tabs: *Tabs, focus: Id) Id {
        if (focus == .none) return focus;
        if (focus != tabs.held) return focus;
        if (tabs.holds(focus)) return focus;
        const back = tabs.restore;
        tabs.restore = .none;
        return back;
    }

    /// An unused Tab, Shift+Tab or Escape: the new focus, or null when the key does not move it.
    pub fn key(tabs: *Tabs, focus: Id, tab_key: TabKey) ?Id {
        const all = tabs.stops.items;
        switch (tab_key) {
            .escape => {
                if (tabs.trap_count > 0) return null;
                if (!tabs.holds(focus)) return null;
                tabs.visible = false;
                return .none;
            },
            .tab, .shift_tab => {
                tabs.order.clearRetainingCapacity();
                for (all) |stop| {
                    if (tabs.trap_count == 0 or stop.trap == tabs.trap_count) {
                        tabs.order.appendAssumeCapacity(stop);
                    }
                }
                const order = tabs.order.items;
                if (order.len == 0) return null;
                std.mem.sort(TabStop, order, {}, less);
                const at = find(order, focus);
                if (at == null and focus != .none and tabs.trap_count == 0) return null;
                const count = order.len;
                const next: usize = switch (tab_key) {
                    .shift_tab => if (at) |index| (index + count - 1) % count else count - 1,
                    else => if (at) |index| (index + 1) % count else 0,
                };
                if (at == null and tabs.trap_count > 0) tabs.restore = focus;
                tabs.visible = true;
                return order[next].id;
            },
        }
    }

    /// End of frame, after the keys.
    pub fn finish(tabs: *Tabs, focus: Id) void {
        tabs.held = if (tabs.holds(focus)) focus else .none;
    }
};

fn find(stops: []const TabStop, id: Id) ?usize {
    if (id == .none) return null;
    for (stops, 0..) |stop, index| {
        if (stop.id == id) return index;
    }
    return null;
}

/// The Tab order: by group path (a shorter path first on a tie), then the declaration order (the
/// sort is stable).
fn less(_: void, a: TabStop, b: TabStop) bool {
    const depth = @min(a.depth, b.depth);
    for (a.path[0..depth], b.path[0..depth]) |left, right| {
        if (left != right) return left < right;
    }
    return a.depth < b.depth;
}

const testing = std.testing;

fn id_of(value: u64) Id {
    return @fromBackingInt(value);
}

test "ymui focus: Tab walks the stops in group order and wraps" {
    var tabs: Tabs = try .init(testing.allocator, 8);
    defer tabs.deinit(testing.allocator);
    tabs.begin_frame();
    try tabs.add(id_of(1), 0);
    tabs.group_begin(1, false);
    try tabs.add(id_of(2), 0);
    tabs.group_end();
    // Index 0 at the top level: before the group of index 1.
    try tabs.add(id_of(3), 0);
    try testing.expectEqual(id_of(1), tabs.key(.none, .tab).?);
    try testing.expect(tabs.visible);
    try testing.expectEqual(id_of(3), tabs.key(id_of(1), .tab).?);
    try testing.expectEqual(id_of(2), tabs.key(id_of(3), .tab).?);
    try testing.expectEqual(id_of(1), tabs.key(id_of(2), .tab).?);
    try testing.expectEqual(id_of(2), tabs.key(id_of(1), .shift_tab).?);
    try testing.expectEqual(id_of(2), tabs.key(.none, .shift_tab).?);
    // A focus on an element that is no stop: Tab is left to the app.
    try testing.expectEqual(@as(?Id, null), tabs.key(id_of(9), .tab));
    // Escape lets a stop's focus go and hides the ring.
    try testing.expectEqual(Id.none, tabs.key(id_of(2), .escape).?);
    try testing.expect(!tabs.visible);
}

test "ymui focus: a trap keeps Tab inside and gives the focus back when it goes" {
    var tabs: Tabs = try .init(testing.allocator, 8);
    defer tabs.deinit(testing.allocator);
    tabs.begin_frame();
    try tabs.add(id_of(1), 0);
    tabs.group_begin(0, true);
    try tabs.add(id_of(2), 0);
    try tabs.add(id_of(3), 0);
    tabs.group_end();
    // Tab from the page enters the trap; the page's focus is kept for later.
    try testing.expectEqual(id_of(2), tabs.key(id_of(1), .tab).?);
    try testing.expectEqual(id_of(3), tabs.key(id_of(2), .tab).?);
    try testing.expectEqual(id_of(2), tabs.key(id_of(3), .tab).?);
    // Escape inside a trap is the trap's own.
    try testing.expectEqual(@as(?Id, null), tabs.key(id_of(2), .escape));
    tabs.finish(id_of(2));
    // The trap is not drawn in the next frame: the focus goes back.
    tabs.begin_frame();
    try tabs.add(id_of(1), 0);
    try testing.expectEqual(id_of(1), tabs.drop_missing(id_of(2)));
}

test "ymui focus: the stops have a limit" {
    var tabs: Tabs = try .init(testing.allocator, 1);
    defer tabs.deinit(testing.allocator);
    tabs.begin_frame();
    try tabs.add(id_of(1), 0);
    try testing.expectError(error.ElementsFull, tabs.add(id_of(2), 0));
}
