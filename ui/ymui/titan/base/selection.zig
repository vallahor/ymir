//! Selection behavior: single or multiple selection over item indexes. No look.

const std = @import("std");

pub const SelectionMode = enum(u8) { single, multiple };
/// How a selection gesture extends the current selection.
pub const SelectGesture = enum(u8) { replace, toggle, range };
pub const SelectionEvent = enum(u8) { unchanged, changed };
pub const Error = error{IndexOutOfRange};

pub fn Selection(comptime capacity: u32) type {
    return struct {
        mode: SelectionMode,
        count: u32,
        bits: std.bit_set.Static(capacity) = .empty,
        anchor: ?u32 = null,

        const Self = @This();

        pub fn init(mode: SelectionMode, count: u32) Self {
            std.debug.assert(count <= capacity);
            return .{ .mode = mode, .count = count };
        }

        pub fn is_selected(selection: *const Self, index: u32) bool {
            return index < selection.count and selection.bits.isSet(index);
        }

        pub fn selected_count(selection: *const Self) u32 {
            return @intCast(selection.bits.count());
        }

        pub fn clear(selection: *Self) SelectionEvent {
            if (selection.bits.count() == 0) return .unchanged;
            selection.bits = .empty;
            selection.anchor = null;
            return .changed;
        }

        pub fn select(selection: *Self, index: u32, gesture: SelectGesture) Error!SelectionEvent {
            if (index >= selection.count) return error.IndexOutOfRange;
            const before = selection.bits;
            const effective: SelectGesture = if (selection.mode == .single) .replace else gesture;
            switch (effective) {
                .replace => {
                    selection.bits = .empty;
                    selection.bits.set(index);
                    selection.anchor = index;
                },
                .toggle => {
                    selection.bits.toggle(index);
                    selection.anchor = index;
                },
                .range => {
                    const anchor = selection.anchor orelse index;
                    selection.bits = .empty;
                    selection.bits.setRangeValue(
                        .{ .start = @min(anchor, index), .end = @max(anchor, index) + 1 },
                        true,
                    );
                },
            }
            return if (before.eql(selection.bits)) .unchanged else .changed;
        }
    };
}

test "titan: base selection single, toggle and range" {
    var single: Selection(16) = .init(.single, 8);
    _ = try single.select(2, .toggle);
    _ = try single.select(5, .toggle);
    try std.testing.expect(single.is_selected(5) and !single.is_selected(2));
    try std.testing.expectEqual(SelectionEvent.unchanged, try single.select(5, .replace));
    try std.testing.expectError(error.IndexOutOfRange, single.select(8, .replace));

    var multi: Selection(16) = .init(.multiple, 8);
    _ = try multi.select(1, .replace);
    _ = try multi.select(4, .range);
    try std.testing.expectEqual(4, multi.selected_count());
    _ = try multi.select(2, .toggle);
    try std.testing.expect(!multi.is_selected(2));
    try std.testing.expectEqual(SelectionEvent.changed, multi.clear());
}
