//! The one check of a session id.

const std = @import("std");

/// The most bytes of a session id.
pub const session_id_bytes_max: u32 = 128;

/// A session id is 1 to 128 bytes of `[A-Za-z0-9_-]`. The id names a folder, so this check
/// keeps path separators, dots and other bytes out of paths.
pub fn validSessionId(id: []const u8) bool {
    if (id.len == 0) return false;
    if (id.len > session_id_bytes_max) return false;
    for (id) |c| {
        const ok = std.ascii.isAlphanumeric(c) or c == '_' or c == '-';
        if (!ok) return false;
    }
    return true;
}

test "ids: session id" {
    const testing = std.testing;
    try testing.expect(validSessionId("s_f1793dfd2fed60f5"));
    try testing.expect(validSessionId("A-z_0"));
    const long: [129]u8 = @splat('a');
    try testing.expect(validSessionId(long[0..128]));
    try testing.expect(!validSessionId(&long));
    try testing.expect(!validSessionId(""));
    try testing.expect(!validSessionId("../x"));
    try testing.expect(!validSessionId("a.b"));
    try testing.expect(!validSessionId("a b"));
    try testing.expect(!validSessionId("a/b"));
    try testing.expect(!validSessionId("a\\b"));
    try testing.expect(!validSessionId("é"));
}
