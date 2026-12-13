//! The MCP client: protocol, names, client, transports, configuration and the tool set.

pub const names = @import("names.zig");
pub const protocol = @import("protocol.zig");
pub const client = @import("client.zig");
pub const stdio = @import("stdio.zig");
pub const config = @import("config.zig");
pub const tools = @import("tools.zig");
pub const http = @import("http.zig");
pub const Servers = @import("servers.zig");
pub const NamespaceState = Servers.NamespaceState;
pub const NamespaceSnapshot = Servers.NamespaceSnapshot;
pub const cli = @import("cli.zig");
test {
    _ = names;
    _ = protocol;
    _ = client;
    _ = stdio;
    _ = config;
    _ = tools;
    _ = http;
    _ = Servers;
    _ = cli;
}
