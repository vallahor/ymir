//! Agent backends: official clients of external products driven with Ymir's codemode as
//! the only tool, built strictly bottom-up by layer.

pub const descriptor = @import("descriptor.zig");
pub const child = @import("child.zig");
pub const mcp_server = @import("mcp_server.zig");
pub const wire = @import("wire.zig");
pub const wire_stream_json = @import("wire_stream_json.zig");
pub const wire_acp = @import("wire_acp.zig");
pub const wire_codex = @import("wire_codex.zig");
pub const session = @import("session.zig");
pub const fold = @import("fold.zig");
pub const products = @import("products.zig");
pub const usage = @import("usage.zig");
pub const agy_db = @import("agy_db.zig");

test {
    _ = descriptor;
    _ = child;
    _ = mcp_server;
    _ = @import("mcp_server_test.zig");
    _ = wire;
    _ = wire_stream_json;
    _ = wire_acp;
    _ = wire_codex;
    _ = session;
    _ = fold;
    _ = products;
    _ = usage;
    _ = agy_db;
}
