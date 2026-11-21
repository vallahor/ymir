//! The one check of a session id.

const std = @import("std");

/// The most bytes of a session id.
pub const SESSION_ID_BYTES_MAX: u32 = 128;

/// A session id is 1 to 128 bytes of `[A-Za-z0-9_-]`. The id names a folder, so this check
/// keeps path separators, dots and other bytes out of paths.
pub fn valid_session_id(id: []const u8) bool {
    if (id.len == 0) return false;
    if (id.len > SESSION_ID_BYTES_MAX) return false;
    for (id) |c| {
        const ok = std.ascii.isAlphanumeric(c) or c == '_' or c == '-';
        if (!ok) return false;
    }
    return true;
}

test "ids: session id" {
    const testing = std.testing;
    try testing.expect(valid_session_id("s_f1793dfd2fed60f5"));
    try testing.expect(valid_session_id("A-z_0"));
    const long: [129]u8 = @splat('a');
    try testing.expect(valid_session_id(long[0..128]));
    try testing.expect(!valid_session_id(&long));
    try testing.expect(!valid_session_id(""));
    try testing.expect(!valid_session_id("../x"));
    try testing.expect(!valid_session_id("a.b"));
    try testing.expect(!valid_session_id("a b"));
    try testing.expect(!valid_session_id("a/b"));
    try testing.expect(!valid_session_id("a\\b"));
    try testing.expect(!valid_session_id("é"));
}
