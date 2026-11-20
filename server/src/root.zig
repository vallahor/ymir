//! The ymir-server library: every server process links it.

pub const build_id: []const u8 = @import("build_options").build_id;
pub const sqlite = @import("store/sqlite.zig");
pub const store = @import("store/store.zig");

test {
    _ = sqlite;
    _ = store;
}
