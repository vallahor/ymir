//! /btw: a side chat beside a session. The host forks the session (`session/fork` side "btw")
//! into a session of its own, out of the session lists; ⌘N shows it (a new copy when the
//! session has none), ⌘⇧T shows the last one again, "/btw question" asks it there.
//! reference: src/gui/app_btw.odin:11 (the design), :44 (btw_open).
const Btw = @This();
const std = @import("std");
const ymir_client = @import("ymir_client");

const ID_MAX = ymir_client.client.SESSION_ID_BYTES_MAX;

/// What a /btw key asks (src/gui/app_input.odin:288, :291).
pub const Open = enum { side, reopen };

/// The refusal when the session on screen has no history yet (src/i18n/i18n.odin:2345).
pub const TEXT_FIRST = "/btw starts after the session's first message";

/// The session whose side session is known, and that side session: one pair, the last one
/// made or shown in this run.
parent_bytes: [ID_MAX]u8 = undefined,
parent_len: u8 = 0,
side_bytes: [ID_MAX]u8 = undefined,
side_len: u8 = 0,

comptime {
    std.debug.assert(ID_MAX <= std.math.maxInt(u8));
}

/// "/btw question" → the question; null for any other text (src/gui/app_btw.odin:38).
pub fn command(text: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, text, "/btw")) return null;
    const rest = text["/btw".len..];
    if (rest.len > 0 and !std.ascii.isWhitespace(rest[0])) return null;
    // ASCII only: a chip at the end keeps its no-break space edge.
    return std.mem.trim(u8, rest, " \t\r\n");
}

/// The session a /btw belongs to: `current`, or its parent when `current` is the side session
/// (src/gui/app_btw.odin:22, btw_parent).
pub fn parent_of(btw: *const Btw, current: []const u8) []const u8 {
    if (btw.side_len > 0 and std.mem.eql(u8, btw.side(), current)) return btw.parent();
    return current;
}

/// The known side session of `parent_id`, else null.
pub fn side_of(btw: *const Btw, parent_id: []const u8) ?[]const u8 {
    if (btw.side_len == 0) return null;
    if (!std.mem.eql(u8, btw.parent(), parent_id)) return null;
    return btw.side();
}

/// Keeps `side_id` as the side session of `parent_id`.
pub fn set(btw: *Btw, parent_id: []const u8, side_id: []const u8) error{SessionIdTooLong}!void {
    if (parent_id.len == 0 or parent_id.len > ID_MAX) return error.SessionIdTooLong;
    if (side_id.len == 0 or side_id.len > ID_MAX) return error.SessionIdTooLong;
    @memcpy(btw.parent_bytes[0..parent_id.len], parent_id);
    btw.parent_len = @intCast(parent_id.len);
    @memcpy(btw.side_bytes[0..side_id.len], side_id);
    btw.side_len = @intCast(side_id.len);
}

fn parent(btw: *const Btw) []const u8 {
    return btw.parent_bytes[0..btw.parent_len];
}

fn side(btw: *const Btw) []const u8 {
    return btw.side_bytes[0..btw.side_len];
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

test {
    _ = @import("btw_test.zig");
}
