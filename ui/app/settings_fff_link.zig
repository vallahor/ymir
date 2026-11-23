//! Client-only Settings commands on the plugin command route.
const std = @import("std");
const client_file = @import("ymir_client").client;
const Client = client_file.Client;
const fff = @import("settings_fff.zig");

pub fn request(
    client: *Client,
    arena: std.mem.Allocator,
    session: []const u8,
    command: fff.Command,
) client_file.Error!?fff.Reply {
    const method = .@"x-ymir/plugin/command";
    if (!client.serves(method)) return null;
    const reply = client.call(arena, method, .{
        .session = session,
        .plugin = "x-ymir/fff",
        .command = @tagName(command),
    }) catch |err| switch (err) {
        error.Remote => return null,
        else => return err,
    };
    const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    return std.json.parseFromValueLeaky(fff.Reply, arena, reply.value, options) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.BadMessage,
        };
}
