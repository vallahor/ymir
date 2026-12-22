//! The search of the session pickers on the host: it finds the sessions that no page loaded yet.
//! The app sets the text, `link.poll_sessions` sends it, and the rows join the loaded ones.

const std = @import("std");
const assert = std.debug.assert;

const SessionSearch = @This();

/// The pause after the last key before the text goes to the host.
pub const DELAY_MS = 150;
/// The requests for one group before the search counts as failed.
pub const TRIES_MAX = 4;
/// The pause before the refused groups are asked again; it grows by the same time.
pub const RETRY_MS = 500;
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
/// The groups to ask again in this round, and those that were asked and gave no rows yet; the
/// rows of the others show already.
again: Groups = .empty,
unanswered: Groups = .empty,
tries: u8 = 0,

const Groups = std.bit_set.Static(std.math.maxInt(u8) + 1);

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
    search.due_ms = 0;
    search.next_group = 0;
    search.again = .empty;
    search.unanswered = .empty;
    search.tries = 1;
}

/// The next group to ask of `count` ones; null: each has its request.
pub fn next(search: *const SessionSearch, count: u8) ?u8 {
    if (search.next_group < count) return search.next_group;
    return if (search.again.findFirstSet()) |group| @intCast(group) else null;
}

pub fn sent(search: *SessionSearch, group: u8) void {
    if (group == search.next_group) search.next_group += 1 else search.again.unset(group);
    search.unanswered.set(group);
}

pub fn answered(search: *SessionSearch, group: u8) void {
    search.unanswered.unset(group);
}

/// No request is out: the search ends, or asks the groups with no answer again after a pause.
/// True: it ended.
pub fn end_round(search: *SessionSearch, now_ms: u64) bool {
    assert(search.state == .loading);
    if (search.unanswered.count() == 0) {
        search.state = .done;
    } else if (search.tries == TRIES_MAX) {
        search.state = .failed;
    } else {
        search.due_ms = now_ms +| @as(u64, RETRY_MS) * search.tries;
        search.tries += 1;
        search.again = search.unanswered;
        search.unanswered = .empty;
    }
    return search.state != .loading;
}

/// What a picker tells of the search beside its rows; null: nothing to tell.
pub fn status_text(search: *const SessionSearch) ?[]const u8 {
    return switch (search.state) {
        .waiting, .loading => "Searching all sessions…",
        .failed => "Could not search all sessions",
        .unsupported => "Only the loaded sessions: this host has no session search",
        .idle, .done => null,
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
