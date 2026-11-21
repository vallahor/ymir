//! The ymir-server library: every server process links it.

pub const build_id: []const u8 = @import("build_options").build_id;
pub const sqlite = @import("store/sqlite.zig");
pub const store = @import("store/store.zig");
pub const clock = @import("clock.zig");
pub const loop = @import("loop/root.zig");
pub const process = @import("process/root.zig");

test {
    _ = sqlite;
    _ = store;
    _ = clock;
    _ = loop;
    _ = process;
}
