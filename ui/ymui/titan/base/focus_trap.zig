//! Focus trap: Tab and Shift+Tab cycle inside a scope and never leave it. No look.

const std = @import("std");

pub const TrapKey = enum(u8) { tab, shift_tab };
pub const TrapEvent = enum(u8) { none, moved, wrapped };

pub const FocusTrap = struct {
    /// Focusable items inside the scope, in tab order.
    count: u32,
    active: ?u32 = null,

    pub fn handle(trap: *FocusTrap, key: TrapKey) TrapEvent {
        if (trap.count == 0) return .none;
        const last = trap.count - 1;
        const current = trap.active orelse {
            trap.active = switch (key) {
                .tab => 0,
                .shift_tab => last,
            };
            return .moved;
        };
        std.debug.assert(current < trap.count);
        switch (key) {
            .tab => {
                if (current == last) {
                    trap.active = 0;
                    return if (trap.count == 1) .none else .wrapped;
                }
                trap.active = current + 1;
            },
            .shift_tab => {
                if (current == 0) {
                    trap.active = last;
                    return if (trap.count == 1) .none else .wrapped;
                }
                trap.active = current - 1;
            },
        }
        return .moved;
    }

    /// Pulls focus back in when it went to an index outside the scope.
    pub fn contain(trap: *FocusTrap, index: ?u32) u32 {
        std.debug.assert(trap.count > 0);
        const fallback = trap.active orelse 0;
        const inside = if (index) |i| (if (i < trap.count) i else fallback) else fallback;
        trap.active = inside;
        return inside;
    }
};

test "titan: base focus trap cycles and contains focus" {
    var trap: FocusTrap = .{ .count = 3 };
    try std.testing.expectEqual(TrapEvent.moved, trap.handle(.tab));
    try std.testing.expectEqual(0, trap.active.?);
    try std.testing.expectEqual(TrapEvent.wrapped, trap.handle(.shift_tab));
    try std.testing.expectEqual(2, trap.active.?);
    try std.testing.expectEqual(TrapEvent.wrapped, trap.handle(.tab));
    try std.testing.expectEqual(0, trap.active.?);
    try std.testing.expectEqual(0, trap.contain(9));
    try std.testing.expectEqual(1, trap.contain(1));
}
