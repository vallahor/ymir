//! One native provider for the catalog and known-wire receiver tests.
const std = @import("std");
const c = @import("ymir_plugin_h");

const Operation = enum {
    register,
    @"provider.label-fixture.models.request",
    @"provider.label-fixture.models.response",
    @"provider.label-fixture.request",
    @"provider.label-fixture.response",
};
const REGISTRATION = "[{\"kind\":\"provider\",\"id\":\"label-fixture\",\"wire\":\"openai\"," ++
    "\"base\":\"https://label.invalid/v1\",\"key_env\":\"LABEL_KEY\",\"models_api\":1," ++
    "\"hook\":\"response\",\"models\":[" ++
    "{\"id\":\"offline\",\"name\":\"Offline Label\",\"window\":4096}]}]";
const ANSWER = "{{\"version\":1,\"models\":[" ++
    "{{\"id\":\"new-route-42\",\"name\":\"{s}\",\"window\":12000}}]}}";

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

fn create(_: c.ymir_plugin_string, context: ?*?*anyopaque) callconv(.c) i32 {
    (context orelse return 1).* = null;
    return 0;
}

fn destroy(_: ?*anyopaque) callconv(.c) void {}

fn invoke(
    _: ?*anyopaque,
    operation: c.ymir_plugin_string,
    input: c.ymir_plugin_string,
    _: c.ymir_plugin_string,
    emit: c.ymir_plugin_emit,
    output: ?*anyopaque,
) callconv(.c) i32 {
    if (operation.len > 64 or input.len > 16_384) return 1;
    const phase = std.meta.stringToEnum(Operation, slice(operation)) orelse return 1;
    var buffer: [256]u8 = undefined;
    const result = run(phase, slice(input), &buffer) orelse return 1;
    (emit orelse return 1)(output, 0, .{ .data = result.ptr, .len = result.len });
    return 0;
}

fn slice(value: c.ymir_plugin_string) []const u8 {
    if (value.len == 0) return "";
    return value.data[0..@intCast(value.len)];
}

fn run(phase: Operation, input: []const u8, buffer: *[256]u8) ?[]const u8 {
    return switch (phase) {
        .register => REGISTRATION,
        .@"provider.label-fixture.models.request" => if (same(input, "{\"version\":1}"))
            "{\"method\":\"GET\",\"path\":\"/v1/models\"}"
        else
            null,
        .@"provider.label-fixture.models.response" => result: {
            const name = if (same(input, "{\"version\":1,\"status\":200,\"body\":\"quartz\"}"))
                "Quartz Finch"
            else if (same(input, "{\"version\":1,\"status\":200,\"body\":\"copper\"}"))
                "Copper Kite"
            else
                return null;
            break :result std.mem.print(buffer, ANSWER, .{name}) catch null;
        },
        .@"provider.label-fixture.request" => request: {
            if (std.mem.find(u8, input, "\"model\":\"new-route-42\"") == null) return null;
            break :request "{\"url\":\"https://label.invalid/v1/chat/completions\"," ++
                "\"headers\":[],\"body\":\"{}\"}";
        },
        .@"provider.label-fixture.response" => response: {
            if (std.mem.find(u8, input, "\"name\":\"remote-name\"") == null) return null;
            if (std.mem.find(u8, input, "\"name\":\"local-name\"") == null) return null;
            break :response "{\"role\":\"assistant\",\"content\":[" ++
                "{\"type\":\"toolCall\",\"id\":\"call-1\"," ++
                "\"name\":\"local-name\",\"arguments\":{}}]}";
        },
    };
}

fn same(left: []const u8, right: []const u8) bool {
    return std.mem.eql(u8, left, right);
}
