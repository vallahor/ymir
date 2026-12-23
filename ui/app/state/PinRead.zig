//! The read of the pinned sessions of one project group that no page has loaded: batches of ids,
//! one request at a time, and a bounded retry. `link.poll_sessions` sends the requests.

const std = @import("std");

const PinRead = @This();

/// The requests for one batch before the sidebar tells of the failure.
pub const TRIES_MAX = 4;
/// The pause before the second request; each later one waits longer by the same time.
pub const RETRY_MS = 1000;

pub const State = enum {
    /// The batch at `at` can go out.
    ready,
    loading,
    /// A request had no good reply; the next one goes out at `due_ms`.
    waiting,
    /// No request got a reply; only `start` asks again.
    failed,
};

state: State = .ready,
/// The place of the next batch in the pin list; null: all pins were asked for.
at: ?u32 = 0,
/// The place after the batch that is out, and the length of the list that it was made from.
next: ?u32 = null,
pins: u32 = 0,
tries: u8 = 0,
due_ms: u64 = 0,

/// All pins are asked for again.
pub const start: PinRead = .{};

/// Whether a batch can go out now.
pub fn is_due(read: *PinRead, now_ms: u64) bool {
    if (read.at == null) return false;
    if (read.state == .waiting and now_ms >= read.due_ms) read.state = .ready;
    return read.state == .ready;
}

pub fn sent(read: *PinRead, next: ?u32, pins: u32) void {
    std.debug.assert(read.state == .ready and read.at != null);
    read.next = next;
    read.pins = pins;
    read.state = .loading;
}

/// The batch came. A pin that went or came since moved the places: the read starts again.
pub fn answered(read: *PinRead, pins: u32) void {
    if (read.state != .loading) return;
    read.* = .{ .at = if (pins == read.pins) read.next else 0 };
}

/// The batch was refused, was late or got lost with its link.
pub fn refused(read: *PinRead, now_ms: u64) void {
    if (read.state != .loading) return;
    read.tries += 1;
    read.state = if (read.tries < TRIES_MAX) .waiting else .failed;
    read.due_ms = now_ms +| @as(u64, RETRY_MS) * read.tries;
}
