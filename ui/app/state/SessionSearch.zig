//! The search of the session pickers on the host: it finds the sessions that no page loaded yet.
//! The app sets the text, `link.poll_sessions` sends it, and the rows join the loaded ones.

const std = @import("std");
const assert = std.debug.assert;

const SessionSearch = @This();

/// The pause after the last key before the text goes to the host.
pub const DELAY_MS = 150;
pub const QUERY_BYTES_MAX = 128;

pub const State = enum {
    idle,
    /// The text changed; it goes to the host at `due_ms`.
    waiting,
    loading,
    done,
    failed,
    /// The host has no search: only the loaded rows are searched.
    unsupported,
};

bytes: [QUERY_BYTES_MAX]u8 = undefined,
len: u8 = 0,
state: State = .idle,
due_ms: u64 = 0,
/// The next sidebar group to ask; each group is one project folder.
next_group: u8 = 0,
/// A group's request failed; the rows of the others still show.
failed: bool = false,

pub fn query(search: *const SessionSearch) []const u8 {
    return search.bytes[0..search.len];
}

/// Takes the text of the open picker, "" with none. True: it is a new text.
pub fn set_query(search: *SessionSearch, text: []const u8, now_ms: u64) bool {
    assert(text.len <= QUERY_BYTES_MAX);
    if (std.mem.eql(u8, text, search.query())) return false;
    @memcpy(search.bytes[0..text.len], text);
    search.len = @intCast(text.len);
    search.state = if (text.len == 0) .idle else .waiting;
    search.due_ms = now_ms +| DELAY_MS;
    return true;
}

/// Every group is asked again, from `link.poll_sessions`.
pub fn start(search: *SessionSearch) void {
    assert(search.len > 0);
    search.state = .loading;
    search.next_group = 0;
    search.failed = false;
}

const SEARCHING_TEXT = "Searching all sessions…";
const FAILED_TEXT = "Could not search all sessions";
const UNSUPPORTED_TEXT = "Only the loaded sessions: this host has no session search";

/// What a picker tells of the search beside its rows; null: nothing to tell.
pub fn status_text(search: *const SessionSearch) ?[]const u8 {
    return switch (search.state) {
        .waiting, .loading => SEARCHING_TEXT,
        .failed => FAILED_TEXT,
        .unsupported => UNSUPPORTED_TEXT,
        .idle, .done => null,
    };
}

/// The heading `name` of a picker's rows with the status after it.
pub fn heading(search: *const SessionSearch, comptime name: []const u8) []const u8 {
    return switch (search.state) {
        .waiting, .loading => name ++ " · " ++ SEARCHING_TEXT,
        .failed => name ++ " · " ++ FAILED_TEXT,
        .unsupported => name ++ " · " ++ UNSUPPORTED_TEXT,
        .idle, .done => name,
    };
}

test "session search: a new text waits, the same text does not start again" {
    var search: SessionSearch = .{};
    try std.testing.expect(!search.set_query("", 10));
    try std.testing.expect(search.set_query("old", 10));
    try std.testing.expectEqual(.waiting, search.state);
    try std.testing.expectEqual(10 + DELAY_MS, search.due_ms);
    search.start();
    try std.testing.expect(!search.set_query("old", 20));
    try std.testing.expectEqual(.loading, search.state);
    try std.testing.expect(search.set_query("", 30));
    try std.testing.expectEqual(.idle, search.state);
}
