//! List navigation: a roving active index moved by arrows, home, end, page keys and typeahead.
//! No look.

const std = @import("std");

pub const ListKey = enum(u8) { previous, next, home, end, page_up, page_down };
pub const NavEvent = enum(u8) { none, moved };
pub const TYPEAHEAD_BYTES_MAX: u32 = 32;
pub const TYPEAHEAD_TIMEOUT_MS: u64 = 600;

pub const ListNav = struct {
    count: u32,
    active: ?u32 = null,
    wrap: bool = false,
    page_size: u32 = 10,
    typed: [TYPEAHEAD_BYTES_MAX]u8 = undefined,
    typed_len: u32 = 0,
    typed_at_ms: u64 = 0,

    pub fn handle(nav: *ListNav, key: ListKey, disabled: []const bool) NavEvent {
        if (nav.count == 0) return .none;
        std.debug.assert(disabled.len == 0 or disabled.len == nav.count);
        const last = nav.count - 1;
        const start = nav.active orelse switch (key) {
            .previous, .end, .page_up => nav.count,
            .next, .home, .page_down => std.math.maxInt(u32),
        };
        const target: u32 = switch (key) {
            .home => first_enabled(disabled, 0, nav.count, .forward) orelse return .none,
            .end => first_enabled(disabled, last, nav.count, .backward) orelse return .none,
            .next => nav.step(start, .forward, disabled) orelse return .none,
            .previous => nav.step(start, .backward, disabled) orelse return .none,
            .page_down => first_enabled(
                disabled,
                if (nav.active) |active|
                    @min(last, active +| nav.page_size)
                else
                    @min(last, nav.page_size -| 1),
                nav.count,
                .backward,
            ) orelse return .none,
            .page_up => first_enabled(
                disabled,
                if (start == nav.count) 0 else start -| nav.page_size,
                nav.count,
                .forward,
            ) orelse return .none,
        };
        if (nav.active == target) return .none;
        nav.active = target;
        return .moved;
    }

    /// Adds `byte` to the typeahead buffer and moves to the next label with that prefix.
    pub fn typeahead(nav: *ListNav, labels: []const []const u8, byte: u8, now_ms: u64) NavEvent {
        std.debug.assert(labels.len == nav.count);
        if (now_ms -| nav.typed_at_ms > TYPEAHEAD_TIMEOUT_MS) nav.typed_len = 0;
        nav.typed_at_ms = now_ms;
        if (nav.typed_len < TYPEAHEAD_BYTES_MAX) {
            nav.typed[nav.typed_len] = std.ascii.toLower(byte);
            nav.typed_len += 1;
        }
        const prefix = nav.typed[0..nav.typed_len];
        const after_active: u32 = if (nav.active) |a| a + 1 else 0;
        const begin: u32 = if (nav.typed_len == 1) after_active else nav.active orelse 0;
        for (0..nav.count) |offset| {
            const index: u32 = @intCast((begin + offset) % nav.count);
            if (std.ascii.startsWithIgnoreCase(labels[index], prefix)) {
                if (nav.active == index) return .none;
                nav.active = index;
                return .moved;
            }
        }
        return .none;
    }

    const Direction = enum { forward, backward };

    fn step(nav: *const ListNav, from: u32, direction: Direction, disabled: []const bool) ?u32 {
        var index = from;
        for (0..nav.count) |_| {
            switch (direction) {
                .forward => {
                    index +%= 1;
                    if (index >= nav.count) {
                        if (!nav.wrap and from != std.math.maxInt(u32)) return null;
                        index = 0;
                    }
                },
                .backward => {
                    if (index == 0) {
                        if (!nav.wrap) return null;
                        index = nav.count;
                    }
                    index -= 1;
                },
            }
            if (!is_disabled(disabled, index)) return index;
        }
        return null;
    }
};

fn is_disabled(disabled: []const bool, index: u32) bool {
    return disabled.len != 0 and disabled[index];
}

fn first_enabled(disabled: []const bool, from: u32, count: u32, direction: ListNav.Direction) ?u32 {
    var index = from;
    for (0..count) |_| {
        if (!is_disabled(disabled, index)) return index;
        switch (direction) {
            .forward => {
                index += 1;
                if (index >= count) return null;
            },
            .backward => {
                if (index == 0) return null;
                index -= 1;
            },
        }
    }
    return null;
}

test "titan: base list nav moves, skips disabled items and wraps" {
    var nav: ListNav = .{ .count = 5 };
    const disabled = [_]bool{ false, true, false, false, false };
    try std.testing.expectEqual(NavEvent.moved, nav.handle(.next, &disabled));
    try std.testing.expectEqual(0, nav.active.?);
    _ = nav.handle(.next, &disabled);
    try std.testing.expectEqual(2, nav.active.?);
    _ = nav.handle(.end, &disabled);
    try std.testing.expectEqual(4, nav.active.?);
    try std.testing.expectEqual(NavEvent.none, nav.handle(.next, &disabled));
    nav.wrap = true;
    _ = nav.handle(.next, &disabled);
    try std.testing.expectEqual(0, nav.active.?);
    _ = nav.handle(.page_down, &.{});
    try std.testing.expectEqual(4, nav.active.?);
    _ = nav.handle(.home, &.{});
    try std.testing.expectEqual(0, nav.active.?);
}

test "titan: base list nav typeahead finds labels by prefix" {
    var nav: ListNav = .{ .count = 4 };
    const labels = [_][]const u8{ "Apple", "Banana", "Blueberry", "Cherry" };
    _ = nav.typeahead(&labels, 'b', 1000);
    try std.testing.expectEqual(1, nav.active.?);
    _ = nav.typeahead(&labels, 'l', 1100);
    try std.testing.expectEqual(2, nav.active.?);
    _ = nav.typeahead(&labels, 'c', 5000);
    try std.testing.expectEqual(3, nav.active.?);
}
