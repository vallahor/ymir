//! Native plugin fixture that writes a marker file in `create` when `config` holds
//! `{"marker":"PATH"}`. Used to prove an untrusted check loads and runs no plugin code.
const std = @import("std");
const c = @import("ymir_plugin_h");

const Operation = enum { register, @"tool.ping" };
const REGISTRATION =
    "[{\"kind\":\"tool\",\"id\":\"ping\",\"description\":\"Ping\",\"input_schema\":\"{}\"}]";

const API: c.ymir_plugin_api = .{
    .struct_size = @sizeOf(c.ymir_plugin_api),
    .abi_major = c.YMIR_PLUGIN_ABI_MAJOR,
    .abi_minor = c.YMIR_PLUGIN_ABI_MINOR,
    .contract_major = c.YMIR_PLUGIN_CONTRACT_MAJOR,
    .create = create,
    .invoke = invoke,
    .destroy = destroy,
};

export fn ymir_plugin_entry(major: u32, _: u32) ?*const c.ymir_plugin_api {
    return if (major == c.YMIR_PLUGIN_ABI_MAJOR) &API else null;
}

fn create(config: c.ymir_plugin_string, context: ?*?*anyopaque) callconv(.c) i32 {
    (context orelse return 1).* = null;
    if (config.data == null or config.len == 0 or config.len > 8192) return 0;
    const text = config.data[0..config.len];
    const key = "\"marker\":\"";
    const start = (std.mem.find(u8, text, key) orelse return 0) + key.len;
    const end = std.mem.findScalarPos(u8, text, start, '"') orelse return 0;
    const path = text[start..end];
    if (path.len == 0) return 0;
    var threaded = std.Io.Threaded.init_single_threaded;
    const io = threaded.io();
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "ran" }) catch return 1;
    return 0;
}

fn destroy(_: ?*anyopaque) callconv(.c) void {}

fn invoke(
    _: ?*anyopaque,
    operation: c.ymir_plugin_string,
    _: c.ymir_plugin_string,
    _: c.ymir_plugin_string,
    emit: c.ymir_plugin_emit,
    output: ?*anyopaque,
) callconv(.c) i32 {
    if (operation.data == null or operation.len > 64) return 1;
    const op = std.meta.stringToEnum(Operation, operation.data[0..operation.len]) orelse
        return 1;
    const payload: []const u8 = switch (op) {
        .register => REGISTRATION,
        .@"tool.ping" => "{\"text\":\"pong\"}",
    };
    (emit orelse return 1)(output, 0, .{ .data = payload.ptr, .len = payload.len });
    return 0;
}
