//! Agent backends: official clients of external products driven with Ymir's codemode as
//! the only tool, built strictly bottom-up by layer.

pub const descriptor = @import("descriptor.zig");
pub const child = @import("child.zig");
pub const mcp_server = @import("mcp_server.zig");

test {
    _ = descriptor;
    _ = child;
    _ = mcp_server;
}
