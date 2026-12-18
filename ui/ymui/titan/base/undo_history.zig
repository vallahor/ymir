//! UndoHistory: a bounded undo and redo history of snapshots in one ring of `CAPACITY` slots.
//! `push` records the state before a change; `undo(current)` gives the state to restore and
//! keeps `current` for redo in the same slot, so undo and redo together never pass the
//! capacity. At the limit the oldest snapshot goes. With a coalescing window, a push within the
//! window of the previous push is dropped: the earlier snapshot already holds the state before
//! the burst (one undo step for a typed word). No call allocates.

const std = @import("std");
const assert = std.debug.assert;

/// What `push` did.
pub const Pushed = enum(u8) {
    recorded,
    /// Inside the coalescing window: the earlier snapshot covers this change.
    coalesced,
    /// Recorded; the oldest snapshot went to make room.
    evicted_oldest,
};

pub fn UndoHistory(comptime T: type, comptime CAPACITY: u32) type {
    comptime assert(CAPACITY > 0);
    return struct {
        slots: [CAPACITY]T = undefined,
        /// The ring slot of the oldest entry.
        start: u32 = 0,
        /// Undo entries: the first `undo_len` entries from `start`.
        undo_len: u32 = 0,
        /// All entries: undo entries, then redo entries (the next redo first).
        total_len: u32 = 0,
        /// Pushes within this many milliseconds of the previous push coalesce; null never.
        coalesce_window_ms: ?u64 = null,
        last_push_ms: ?u64 = null,

        const History = @This();
        pub const capacity = CAPACITY;

        pub fn init(coalesce_window_ms: ?u64) History {
            return .{ .coalesce_window_ms = coalesce_window_ms };
        }

        /// Records `before`, the state before a change at time `now_ms`; the redo entries go.
        pub fn push(history: *History, before: T, now_ms: u64) Pushed {
            const coalesce = history.within_window(now_ms) and history.undo_len > 0;
            history.last_push_ms = now_ms;
            history.total_len = history.undo_len;
            if (coalesce) return .coalesced;
            var result: Pushed = .recorded;
            if (history.total_len == CAPACITY) {
                history.start = (history.start + 1) % CAPACITY;
                history.undo_len -= 1;
                history.total_len -= 1;
                result = .evicted_oldest;
            }
            history.slots[history.slot(history.undo_len)] = before;
            history.undo_len += 1;
            history.total_len = history.undo_len;
            assert(history.total_len <= CAPACITY);
            return result;
        }

        /// The state to restore, or null when there is nothing to undo. `current` becomes the
        /// next redo entry.
        pub fn undo(history: *History, current: T) ?T {
            if (history.undo_len == 0) return null;
            history.last_push_ms = null;
            history.undo_len -= 1;
            const index = history.slot(history.undo_len);
            const out = history.slots[index];
            history.slots[index] = current;
            return out;
        }

        /// The state to restore, or null when there is nothing to redo. `current` becomes the
        /// next undo entry.
        pub fn redo(history: *History, current: T) ?T {
            if (history.undo_len == history.total_len) return null;
            history.last_push_ms = null;
            const index = history.slot(history.undo_len);
            const out = history.slots[index];
            history.slots[index] = current;
            history.undo_len += 1;
            assert(history.undo_len <= history.total_len);
            return out;
        }

        pub fn can_undo(history: *const History) bool {
            return history.undo_len > 0;
        }

        pub fn can_redo(history: *const History) bool {
            return history.total_len > history.undo_len;
        }

        pub fn undo_count(history: *const History) u32 {
            return history.undo_len;
        }

        pub fn redo_count(history: *const History) u32 {
            return history.total_len - history.undo_len;
        }

        pub fn clear(history: *History) void {
            history.start = 0;
            history.undo_len = 0;
            history.total_len = 0;
            history.last_push_ms = null;
        }

        /// For a history of operations (an entry holds a change, not a state): steps back one
        /// entry and returns it. The entry stays in its slot as the next redo entry, so the
        /// caller applies its inverse to undo it.
        pub fn step_back(history: *History) ?*const T {
            if (history.undo_len == 0) return null;
            history.last_push_ms = null;
            history.undo_len -= 1;
            return &history.slots[history.slot(history.undo_len)];
        }

        /// For a history of operations: steps forward one entry and returns it to apply again.
        pub fn step_forward(history: *History) ?*const T {
            if (history.undo_len == history.total_len) return null;
            history.last_push_ms = null;
            const index = history.slot(history.undo_len);
            history.undo_len += 1;
            assert(history.undo_len <= history.total_len);
            return &history.slots[index];
        }

        /// The newest undo entry when no redo entry waits, to extend it in place (a typed word
        /// as one step of an operation history); null otherwise.
        pub fn newest(history: *History) ?*T {
            if (history.undo_len == 0) return null;
            if (history.total_len != history.undo_len) return null;
            return &history.slots[history.slot(history.undo_len - 1)];
        }

        fn within_window(history: *const History, now_ms: u64) bool {
            const window = history.coalesce_window_ms orelse return false;
            const last = history.last_push_ms orelse return false;
            if (now_ms < last) return false;
            return now_ms - last <= window;
        }

        fn slot(history: *const History, offset: u32) u32 {
            assert(offset < CAPACITY);
            return (history.start + offset) % CAPACITY;
        }
    };
}

test "titan: undo history undoes, redoes and drops the redo branch on a push" {
    var history: UndoHistory(u32, 4) = .init(null);
    try std.testing.expect(!history.can_undo());
    try std.testing.expectEqual(null, history.undo(0));
    _ = history.push(0, 0);
    _ = history.push(1, 10);
    _ = history.push(2, 20);
    // The document is now 3.
    try std.testing.expectEqual(2, history.undo(3));
    try std.testing.expectEqual(1, history.undo(2));
    try std.testing.expect(history.can_redo());
    try std.testing.expectEqual(2, history.redo(1));
    try std.testing.expectEqual(3, history.redo(2));
    try std.testing.expectEqual(null, history.redo(3));
    try std.testing.expectEqual(2, history.undo(3));
    try std.testing.expectEqual(1, history.redo_count());
    _ = history.push(2, 30);
    try std.testing.expect(!history.can_redo());
    try std.testing.expectEqual(3, history.undo_count());
    history.clear();
    try std.testing.expect(!history.can_undo());
    try std.testing.expect(!history.can_redo());
}

test "titan: undo history evicts the oldest at capacity and coalesces in the window" {
    var history: UndoHistory(u8, 3) = .init(null);
    _ = history.push('a', 0);
    _ = history.push('b', 0);
    _ = history.push('c', 0);
    try std.testing.expectEqual(Pushed.evicted_oldest, history.push('d', 0));
    try std.testing.expectEqual('d', history.undo('e'));
    try std.testing.expectEqual('c', history.undo('d'));
    try std.testing.expectEqual('b', history.undo('c'));
    try std.testing.expectEqual(null, history.undo('b'));
    try std.testing.expectEqual(3, history.redo_count());

    var typed: UndoHistory(u8, 8) = .init(500);
    try std.testing.expectEqual(Pushed.recorded, typed.push(0, 1000));
    try std.testing.expectEqual(Pushed.coalesced, typed.push(1, 1200));
    try std.testing.expectEqual(Pushed.coalesced, typed.push(2, 1700));
    try std.testing.expectEqual(Pushed.recorded, typed.push(3, 2300));
    // A clock that goes back does not coalesce.
    try std.testing.expectEqual(Pushed.recorded, typed.push(4, 100));
    try std.testing.expectEqual(4, typed.undo(5));
    try std.testing.expectEqual(3, typed.undo(4));
    try std.testing.expectEqual(0, typed.undo(3));
    // An undo ends the window.
    try std.testing.expectEqual(Pushed.recorded, typed.push(0, 101));
}

test "titan: undo history steps over an operation log and extends the newest entry" {
    var history: UndoHistory(u32, 4) = .init(null);
    try std.testing.expectEqual(null, history.step_back());
    try std.testing.expectEqual(null, history.newest());
    _ = history.push(10, 0);
    _ = history.push(20, 0);
    history.newest().?.* = 21;
    try std.testing.expectEqual(21, history.step_back().?.*);
    // With a redo entry waiting, the newest entry is not extended.
    try std.testing.expectEqual(null, history.newest());
    try std.testing.expectEqual(10, history.step_back().?.*);
    try std.testing.expectEqual(null, history.step_back());
    try std.testing.expectEqual(10, history.step_forward().?.*);
    try std.testing.expectEqual(21, history.step_forward().?.*);
    try std.testing.expectEqual(null, history.step_forward());
    try std.testing.expectEqual(2, history.undo_count());
}
