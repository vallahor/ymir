//! /btw: a side chat beside a session. The host forks the session (`session/fork` side "btw")
//! into a session of its own, out of the session lists; ⌘N shows it as a center tab next to Main
//! (a new copy when the session has none), ⌘⇧T reopens the last used one, and "/btw question"
//! asks it there.
//! reference: src/gui/app_btw.odin:11 (the design), :44 (btw_open), :85 (btw_close).
const Btw = @This();
const std = @import("std");
const titan = @import("titan");
const ymir_client = @import("ymir_client");
const wire = ymir_client.wire;
const status_file = @import("../../layouts/status/status.zig");

const ID_MAX = ymir_client.client.SESSION_ID_BYTES_MAX;
const ENTRIES_MAX: usize = 16;
/// Max bytes kept from the first line of the `/btw` side session's last asked question.
pub const ASKED_BYTES_MAX: usize = 128;

/// What a /btw key asks (src/gui/app_input.odin:288, :291).
pub const Open = enum { side, reopen };

/// The refusal when the session on screen has no history yet (src/i18n/i18n.odin:2345).
pub const TEXT_FIRST = "/btw starts after the session's first message";

/// Tooltip for the `/btw` center tab (src/i18n/i18n.odin:2340).
pub const TEXT_TIP = "A side chat on a copy of this session, in the session's security mode" ++
    " · ⌘N · reopen the last one ⌘⇧T";

/// The side session removed by `close`: unused copies are deleted, used ones kept for ⌘⇧T.
pub const Closed = struct {
    side_bytes: [ID_MAX]u8 = undefined,
    side_len: u8 = 0,
    used: bool = false,

    pub fn side(closed: *const Closed) []const u8 {
        return closed.side_bytes[0..closed.side_len];
    }
};
/// Attention transition emitted by a `/btw` side session for background notifications.
pub const NoticeKind = enum(u8) { none, input, failed, done };

/// One pending notification from a `/btw` side session.
pub const Notice = struct {
    kind: NoticeKind = .none,
    side_bytes: [ID_MAX]u8 = undefined,
    side_len: u8 = 0,
    asked_bytes: [ASKED_BYTES_MAX]u8 = undefined,
    asked_len: u8 = 0,

    pub fn side(notice: *const Notice) []const u8 {
        return notice.side_bytes[0..notice.side_len];
    }

    pub fn asked(notice: *const Notice) []const u8 {
        return notice.asked_bytes[0..notice.asked_len];
    }
};

const Entry = struct {
    parent_bytes: [ID_MAX]u8 = undefined,
    parent_len: u8 = 0,
    /// Open `/btw` tab side session id; empty when closed.
    side_bytes: [ID_MAX]u8 = undefined,
    side_len: u8 = 0,
    /// True once a turn runs in `side` or when `side` was reopened with history.
    used: bool = false,
    /// Most recently closed used `/btw` session id for ⌘⇧T reopen.
    last_bytes: [ID_MAX]u8 = undefined,
    last_len: u8 = 0,
    /// First line of the last question sent in the open `/btw` side session.
    asked_bytes: [ASKED_BYTES_MAX]u8 = undefined,
    asked_len: u8 = 0,
    /// Preserved question of `last_bytes` across close/reopen.
    last_asked_bytes: [ASKED_BYTES_MAX]u8 = undefined,
    last_asked_len: u8 = 0,
    /// Security mode currently in force for the open `/btw` side session, if known.
    side_mode: ?status_file.Mode = null,
    /// Live turn status of the open `/btw` side session, isolated from its parent.
    side_status: wire.SessionStatus = .idle,
    /// True when the open `/btw` side session failed or its runner exited.
    side_failed: bool = false,
    /// True when the open `/btw` side session has an unanswered request card.
    side_waiting: bool = false,
    /// True when the open `/btw` side session completed a turn while not active.
    side_unread: bool = false,
    /// Pending Stop timestamp for the open `/btw` side session, isolated from Main.
    side_stopping_ms: ?u64 = null,
    /// Pending background alert transition for the open `/btw` side session.
    pending_notice: NoticeKind = .none,
    fn parent(entry: *const Entry) []const u8 {
        return entry.parent_bytes[0..entry.parent_len];
    }

    fn side(entry: *const Entry) []const u8 {
        return entry.side_bytes[0..entry.side_len];
    }

    fn last(entry: *const Entry) []const u8 {
        return entry.last_bytes[0..entry.last_len];
    }

    fn asked(entry: *const Entry) []const u8 {
        return entry.asked_bytes[0..entry.asked_len];
    }
};

entries: [ENTRIES_MAX]Entry = @splat(.{}),
count: u8 = 0,

comptime {
    std.debug.assert(ID_MAX <= std.math.maxInt(u8));
    std.debug.assert(ASKED_BYTES_MAX <= std.math.maxInt(u8));
}

/// "/btw question" → the question; null for any other text (src/gui/app_btw.odin:38).
pub fn command(text: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, text, "/btw")) return null;
    const rest = text["/btw".len..];
    if (rest.len > 0 and !std.ascii.isWhitespace(rest[0])) return null;
    // ASCII only: a chip at the end keeps its no-break space edge.
    return std.mem.trim(u8, rest, " \t\r\n");
}

/// The session a /btw belongs to: `current`, or its parent when `current` is an open side
/// session (src/gui/app_btw.odin:22, btw_parent).
pub fn parent_of(btw: *const Btw, current: []const u8) []const u8 {
    for (btw.entries[0..btw.count]) |*entry| {
        if (entry.side_len > 0 and std.mem.eql(u8, entry.side(), current)) return entry.parent();
    }
    return current;
}

/// True when `current` is an active `/btw` side session.
pub fn is_side(btw: *const Btw, current: []const u8) bool {
    for (btw.entries[0..btw.count]) |*entry| {
        if (entry.side_len > 0 and std.mem.eql(u8, entry.side(), current)) return true;
    }
    return false;
}

/// The open side session of `parent_id`, else null.
pub fn side_of(btw: *const Btw, parent_id: []const u8) ?[]const u8 {
    const entry = btw.find_const(parent_id) orelse return null;
    if (entry.side_len == 0) return null;
    return entry.side();
}

/// The last closed used side session of `parent_id` (for ⌘⇧T), else null.
pub fn last_of(btw: *const Btw, parent_id: []const u8) ?[]const u8 {
    const entry = btw.find_const(parent_id) orelse return null;
    if (entry.last_len == 0) return null;
    return entry.last();
}

/// First line of the last question asked in `parent_id`'s open `/btw`, or empty.
pub fn asked_of(btw: *const Btw, parent_id: []const u8) []const u8 {
    const entry = btw.find_const(parent_id) orelse return "";
    if (entry.side_len == 0) return "";
    return entry.asked();
}

/// Security mode currently recorded for `parent_id`'s open `/btw`, if known.
pub fn mode_of(btw: *const Btw, parent_id: []const u8) ?status_file.Mode {
    const entry = btw.find_const(parent_id) orelse return null;
    if (entry.side_len == 0) return null;
    return entry.side_mode;
}

/// Live turn status of `parent_id`'s open `/btw`, or `.idle` when closed.
pub fn status_of(btw: *const Btw, parent_id: []const u8) wire.SessionStatus {
    const entry = btw.find_const(parent_id) orelse return .idle;
    if (entry.side_len == 0) return .idle;
    return entry.side_status;
}

/// True when `parent_id`'s open `/btw` failed or its runner exited.
pub fn failed_of(btw: *const Btw, parent_id: []const u8) bool {
    const entry = btw.find_const(parent_id) orelse return false;
    if (entry.side_len == 0) return false;
    return entry.side_failed;
}

/// True when `parent_id`'s open `/btw` has an unanswered request card.
pub fn waiting_of(btw: *const Btw, parent_id: []const u8) bool {
    const entry = btw.find_const(parent_id) orelse return false;
    if (entry.side_len == 0) return false;
    return entry.side_waiting;
}

/// True when `parent_id`'s open `/btw` completed a turn in the background.
pub fn unread_of(btw: *const Btw, parent_id: []const u8) bool {
    const entry = btw.find_const(parent_id) orelse return false;
    if (entry.side_len == 0) return false;
    return entry.side_unread;
}

/// Pending Stop timestamp for open `/btw` side `session_id`, else null.
pub fn stopping_ms_of(btw: *const Btw, session_id: []const u8) ?u64 {
    const entry = btw.find_side_const(session_id) orelse return null;
    return entry.side_stopping_ms;
}

/// True when any open `/btw` side session is actively running a turn.
pub fn any_running(btw: *const Btw) bool {
    for (btw.entries[0..btw.count]) |*entry| {
        if (entry.side_len > 0 and entry.side_status == .running) return true;
    }
    return false;
}
/// Keeps `side_id` as the open (initially unused) side session of `parent_id`.
pub fn set(btw: *Btw, parent_id: []const u8, side_id: []const u8) error{SessionIdTooLong}!void {
    try btw.attach(parent_id, side_id, false);
}

/// Reattaches `side_id` as the open side session of `parent_id`, marked used (has history).
pub fn reopen(btw: *Btw, parent_id: []const u8, side_id: []const u8) error{SessionIdTooLong}!void {
    try btw.attach(parent_id, side_id, true);
}

/// Marks the open side session `session_id` as used so closing keeps it for ⌘⇧T.
pub fn mark_used(btw: *Btw, session_id: []const u8) void {
    for (btw.entries[0..btw.count]) |*entry| {
        if (entry.side_len > 0 and std.mem.eql(u8, entry.side(), session_id)) {
            entry.used = true;
            return;
        }
    }
}

/// Marks `session_id` as used and remembers the trimmed first line of `question` for the sidebar.
pub fn mark_asked(btw: *Btw, session_id: []const u8, question: []const u8) void {
    for (btw.entries[0..btw.count]) |*entry| {
        if (entry.side_len == 0 or !std.mem.eql(u8, entry.side(), session_id)) continue;
        entry.used = true;
        const line = if (std.mem.findAny(u8, question, "\r\n")) |nl|
            question[0..nl]
        else
            question;
        const trimmed = std.mem.trim(u8, line, " \t\r\n");
        if (trimmed.len == 0) return;
        const kept = titan.markdown.clip_utf8(trimmed, ASKED_BYTES_MAX);
        @memcpy(entry.asked_bytes[0..kept.len], kept);
        entry.asked_len = @intCast(kept.len);
        return;
    }
}

/// Records the active security mode of an open `/btw` side session.
pub fn set_mode(btw: *Btw, session_id: []const u8, mode: status_file.Mode) void {
    const entry = btw.find_side(session_id) orelse return;
    entry.side_mode = mode;
}

/// Updates the live turn status of open `/btw` side `session_id`. Returns true if matched.
pub fn set_status(btw: *Btw, session_id: []const u8, status: wire.SessionStatus) bool {
    const entry = btw.find_side(session_id) orelse return false;
    const prev = entry.side_status;
    entry.side_status = status;
    switch (status) {
        .running => {
            entry.side_unread = false;
            entry.side_failed = false;
            entry.pending_notice = .none;
        },
        .idle => {
            entry.side_stopping_ms = null;
            if (prev == .running and !entry.side_failed and entry.pending_notice == .none) {
                entry.pending_notice = .done;
            }
        },
        .interrupted => {
            entry.side_stopping_ms = null;
        },
    }
    return true;
}

/// Sets or clears the pending Stop timestamp of open `/btw` side `session_id`.
pub fn set_stopping_ms(btw: *Btw, session_id: []const u8, ms: ?u64) void {
    const entry = btw.find_side(session_id) orelse return;
    entry.side_stopping_ms = ms;
}

/// Sets or clears the unread badge of open `/btw` side `session_id`.
pub fn set_unread(btw: *Btw, session_id: []const u8, unread: bool) void {
    const entry = btw.find_side(session_id) orelse return;
    const prev = entry.side_unread;
    entry.side_unread = unread;
    if (unread and !prev and !entry.side_failed and entry.pending_notice == .none) {
        entry.pending_notice = .done;
    } else if (!unread and entry.pending_notice == .done) {
        entry.pending_notice = .none;
    }
}

/// Sets or clears the failure state of open `/btw` side `session_id`.
pub fn set_failed(btw: *Btw, session_id: []const u8, failed: bool) void {
    const entry = btw.find_side(session_id) orelse return;
    const prev = entry.side_failed;
    entry.side_failed = failed;
    if (failed and !prev) entry.pending_notice = .failed;
}

/// Sets or clears the waiting state of open `/btw` side `session_id`.
pub fn set_waiting(btw: *Btw, session_id: []const u8, waiting: bool) void {
    const entry = btw.find_side(session_id) orelse return;
    const prev = entry.side_waiting;
    entry.side_waiting = waiting;
    if (waiting and !prev) entry.pending_notice = .input;
}

/// Syncs waiting and failed attention flags of open `/btw` side `session_id`.
pub fn set_attention(btw: *Btw, session_id: []const u8, waiting: bool, failed: bool) void {
    const entry = btw.find_side(session_id) orelse return;
    const prev_waiting = entry.side_waiting;
    const prev_failed = entry.side_failed;
    entry.side_waiting = waiting;
    entry.side_failed = failed;
    if (failed and !prev_failed) {
        entry.pending_notice = .failed;
    } else if (waiting and !prev_waiting) {
        entry.pending_notice = .input;
    }
}

/// Consumes the next pending `/btw` side-chat notification for a side session that is not
/// currently focused. Respects `attention_only` (suppresses `.done`, keeps `.failed` and `.input`).
pub fn take_notice(btw: *Btw, current_session: ?[]const u8, attention_only: bool) ?Notice {
    for (btw.entries[0..btw.count]) |*entry| {
        if (entry.side_len == 0 or entry.pending_notice == .none) continue;
        const kind = entry.pending_notice;
        entry.pending_notice = .none;
        if (current_session) |cur| {
            if (std.mem.eql(u8, entry.side(), cur)) continue;
        }
        if (attention_only and kind == .done) continue;
        var out: Notice = .{
            .kind = kind,
            .side_len = entry.side_len,
            .asked_len = entry.asked_len,
        };
        @memcpy(out.side_bytes[0..entry.side_len], entry.side());
        @memcpy(out.asked_bytes[0..entry.asked_len], entry.asked());
        return out;
    }
    return null;
}
/// Clears any pending `/btw` notification for `session_id` (e.g. while it is focused).
pub fn clear_notice(btw: *Btw, session_id: []const u8) void {
    const entry = btw.find_side(session_id) orelse return;
    entry.pending_notice = .none;
}
/// Drops the remembered closed side session for `parent_id` (e.g. if removed on the host).
pub fn clear_last(btw: *Btw, parent_id: []const u8) void {
    const entry = btw.find(parent_id) orelse return;
    entry.last_len = 0;
    entry.last_asked_len = 0;
}

/// Detaches the open side session of `parent_id`. If used, keeps it as `last_of` for ⌘⇧T.
pub fn close(btw: *Btw, parent_id: []const u8) ?Closed {
    const entry = btw.find(parent_id) orelse return null;
    if (entry.side_len == 0) return null;
    var closed: Closed = .{ .side_len = entry.side_len, .used = entry.used };
    @memcpy(closed.side_bytes[0..entry.side_len], entry.side());
    if (entry.used) {
        @memcpy(entry.last_bytes[0..entry.side_len], entry.side());
        entry.last_len = entry.side_len;
        @memcpy(entry.last_asked_bytes[0..entry.asked_len], entry.asked());
        entry.last_asked_len = entry.asked_len;
    }
    entry.side_len = 0;
    entry.used = false;
    entry.asked_len = 0;
    entry.side_mode = null;
    entry.side_status = .idle;
    entry.side_failed = false;
    entry.side_waiting = false;
    entry.side_unread = false;
    entry.side_stopping_ms = null;
    entry.pending_notice = .none;
    return closed;
}

fn attach(
    btw: *Btw,
    parent_id: []const u8,
    side_id: []const u8,
    used: bool,
) error{SessionIdTooLong}!void {
    if (parent_id.len == 0 or parent_id.len > ID_MAX) return error.SessionIdTooLong;
    if (side_id.len == 0 or side_id.len > ID_MAX) return error.SessionIdTooLong;
    const entry = btw.find_or_add(parent_id);
    const restoring = used and entry.last_len > 0 and std.mem.eql(u8, entry.last(), side_id);
    @memcpy(entry.side_bytes[0..side_id.len], side_id);
    entry.side_len = @intCast(side_id.len);
    entry.used = used;
    entry.side_mode = null;
    entry.side_status = .idle;
    entry.side_failed = false;
    entry.side_waiting = false;
    entry.side_unread = false;
    entry.side_stopping_ms = null;
    entry.pending_notice = .none;
    if (restoring) {
        @memcpy(
            entry.asked_bytes[0..entry.last_asked_len],
            entry.last_asked_bytes[0..entry.last_asked_len],
        );
        entry.asked_len = entry.last_asked_len;
    } else {
        entry.asked_len = 0;
    }
}

fn find_const(btw: *const Btw, parent_id: []const u8) ?*const Entry {
    for (btw.entries[0..btw.count]) |*entry| {
        if (std.mem.eql(u8, entry.parent(), parent_id)) return entry;
    }
    return null;
}

fn find(btw: *Btw, parent_id: []const u8) ?*Entry {
    for (btw.entries[0..btw.count]) |*entry| {
        if (std.mem.eql(u8, entry.parent(), parent_id)) return entry;
    }
    return null;
}

fn find_side_const(btw: *const Btw, session_id: []const u8) ?*const Entry {
    for (btw.entries[0..btw.count]) |*entry| {
        if (entry.side_len > 0 and std.mem.eql(u8, entry.side(), session_id)) return entry;
    }
    return null;
}

fn find_side(btw: *Btw, session_id: []const u8) ?*Entry {
    for (btw.entries[0..btw.count]) |*entry| {
        if (entry.side_len > 0 and std.mem.eql(u8, entry.side(), session_id)) return entry;
    }
    return null;
}
fn find_or_add(btw: *Btw, parent_id: []const u8) *Entry {
    if (btw.find(parent_id)) |entry| return entry;
    if (btw.count < ENTRIES_MAX) {
        const idx = btw.count;
        btw.count += 1;
        btw.entries[idx] = .{};
        @memcpy(btw.entries[idx].parent_bytes[0..parent_id.len], parent_id);
        btw.entries[idx].parent_len = @intCast(parent_id.len);
        return &btw.entries[idx];
    }
    // Shift out the oldest entry when full.
    std.mem.copyForwards(Entry, btw.entries[0 .. ENTRIES_MAX - 1], btw.entries[1..ENTRIES_MAX]);
    const last_idx = ENTRIES_MAX - 1;
    btw.entries[last_idx] = .{};
    @memcpy(btw.entries[last_idx].parent_bytes[0..parent_id.len], parent_id);
    btw.entries[last_idx].parent_len = @intCast(parent_id.len);
    return &btw.entries[last_idx];
}

// reference: src/gui/app_btw_test.odin:6
test "btw: the command takes the question" {
    try std.testing.expectEqualStrings("is it tested?", command("/btw  is it tested?\n").?);
    try std.testing.expectEqualStrings("", command("/btw").?);
    try std.testing.expectEqual(null, command("/btwx hi"));
    try std.testing.expectEqual(null, command("ask /btw"));
    const chip = "see \u{a0}dot.png\u{a0}";
    try std.testing.expectEqualStrings(chip, command("/btw " ++ chip).?);
}

test "btw: close discards unused copy and keeps used copy for reopen per parent" {
    var btw: Btw = .{};
    try btw.set("s_a", "b_unused");
    try std.testing.expect(btw.is_side("b_unused"));
    try std.testing.expectEqualStrings("s_a", btw.parent_of("b_unused"));
    try std.testing.expectEqualStrings("b_unused", btw.side_of("s_a").?);
    const c1 = btw.close("s_a").?;
    try std.testing.expectEqualStrings("b_unused", c1.side());
    try std.testing.expect(!c1.used);
    try std.testing.expectEqual(null, btw.side_of("s_a"));
    try std.testing.expectEqual(null, btw.last_of("s_a"));

    try btw.set("s_a", "b_used");
    try btw.set("s_b", "b_other");
    btw.mark_used("b_used");
    const c2 = btw.close("s_a").?;
    try std.testing.expect(c2.used);
    try std.testing.expectEqualStrings("b_used", btw.last_of("s_a").?);
    try std.testing.expectEqualStrings("b_other", btw.side_of("s_b").?);
    try btw.reopen("s_a", "b_used");
    try std.testing.expect(btw.is_side("b_used"));
    const c3 = btw.close("s_a").?;
    try std.testing.expect(c3.used);
}

test {
    _ = @import("btw_test.zig");
}
