//! The custom-wire provider as a native plugin: the same NDJSON protocol as the Lua example
//! (examples/plugins/custom_wire_lua), written against sdk/plugin/ymir_plugin.h only. The
//! host owns HTTP and framing; this library builds the request body and maps complete NDJSON
//! records to normalized events. It keeps no state between calls: the stream state goes
//! back and forth as JSON.
const std = @import("std");
const c = @import("ymir_plugin_h");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;

const PROVIDER_ID = "custom-wire";
const DEFAULT_BASE = "http://127.0.0.1:8787/infer";
const DEFAULT_MODELS = "[{\"id\":\"custom-chat\",\"name\":\"Custom Chat\",\"window\":64000}]";
const JSON_INTEGER_MAX: i64 = (1 << 53) - 1;

const API: c.ymir_plugin_api = .{
    .struct_size = @sizeOf(c.ymir_plugin_api),
    .abi_major = c.YMIR_PLUGIN_ABI_MAJOR,
    .abi_minor = c.YMIR_PLUGIN_ABI_MINOR,
    .contract_major = c.YMIR_PLUGIN_CONTRACT_MAJOR,
    .create = create,
    .invoke = invoke,
    .destroy = destroy,
};

export fn ymir_plugin_entry(abi_major: u32, max_minor: u32) ?*const c.ymir_plugin_api {
    _ = max_minor;
    if (abi_major != c.YMIR_PLUGIN_ABI_MAJOR) return null;
    return &API;
}

fn create(config: c.ymir_plugin_string, plugin_ctx: ?*?*anyopaque) callconv(.c) i32 {
    _ = config;
    plugin_ctx.?.* = null;
    return 0;
}

fn destroy(plugin_ctx: ?*anyopaque) callconv(.c) void {
    _ = plugin_ctx;
}

const Operation = enum { register, @"provider.custom-wire.request", @"provider.custom-wire.stream" };

fn invoke(
    plugin_ctx: ?*anyopaque,
    operation: c.ymir_plugin_string,
    input: c.ymir_plugin_string,
    config: c.ymir_plugin_string,
    emit: c.ymir_plugin_emit,
    emit_ctx: ?*anyopaque,
) callconv(.c) i32 {
    _ = plugin_ctx;
    var arena_state: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text = slice(operation);
    const result = run(arena, text, slice(input), slice(config)) catch |err| switch (err) {
        error.OutOfMemory => Result{ .failed = "custom-wire: out of memory" },
    };
    switch (result) {
        .ok => |out| {
            emit.?(emit_ctx, 0, string(out));
            return 0;
        },
        .failed => |why| {
            emit.?(emit_ctx, 1, string(why));
            return 1;
        },
    }
}

const Result = union(enum) { ok: []const u8, failed: []const u8 };

fn run(arena: Allocator, operation: []const u8, input: []const u8, config_text: []const u8) error{OutOfMemory}!Result {
    const op = std.meta.stringToEnum(Operation, operation) orelse return .{ .failed = try std.fmt.allocPrint(
        arena,
        "custom-wire: unsupported operation {s}; expected register, provider." ++ PROVIDER_ID ++ ".request or provider." ++ PROVIDER_ID ++ ".stream",
        .{operation},
    ) };
    const config = parse(arena, config_text) orelse return .{ .failed = "custom-wire: the configuration is not JSON" };
    const in = parse(arena, input) orelse return .{ .failed = "custom-wire: the input is not JSON" };
    return switch (op) {
        .register => register(arena, config),
        .@"provider.custom-wire.request" => request(arena, in, config),
        .@"provider.custom-wire.stream" => stream(arena, in),
    };
}

fn register(arena: Allocator, config: Value) error{OutOfMemory}!Result {
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    write_register(w, config) catch return error.OutOfMemory;
    return .{ .ok = out.written() };
}

fn write_register(w: *std.Io.Writer, config: Value) std.Io.Writer.Error!void {
    try w.writeAll("[{\"kind\":\"provider\",\"id\":\"" ++ PROVIDER_ID ++ "\",\"wire\":\"custom\",\"provider_api\":1,\"framing\":\"ndjson\",\"base\":");
    try std.json.Stringify.encodeJsonString(text_of(member(config, "base")) orelse DEFAULT_BASE, .{}, w);
    try w.writeAll(",\"models\":");
    if (member(config, "models")) |models| try std.json.Stringify.value(models, .{}, w) else try w.writeAll(DEFAULT_MODELS);
    try w.writeAll("}]");
}

const Role = enum { user, assistant, toolResult };
const BlockType = enum { text, thinking, toolCall };

fn request(arena: Allocator, input: Value, config: Value) error{OutOfMemory}!Result {
    const version = member(input, "version") orelse return .{ .failed = "custom-wire: unsupported request version" };
    if (version != .integer or version.integer != 1) return .{ .failed = "custom-wire: unsupported request version" };
    const messages = member(input, "messages") orelse return .{ .failed = "custom-wire: messages must be an array" };
    if (messages != .array) return .{ .failed = "custom-wire: messages must be an array" };
    for (messages.array.items) |message| {
        _ = std.meta.stringToEnum(Role, text_of(member(message, "role")) orelse "") orelse return .{ .failed = "custom-wire: unsupported message role" };
        const content = member(message, "content") orelse return .{ .failed = "custom-wire: message content must be an array" };
        if (content != .array) return .{ .failed = "custom-wire: message content must be an array" };
        for (content.array.items) |block| {
            _ = std.meta.stringToEnum(BlockType, text_of(member(block, "type")) orelse "") orelse
                return .{ .failed = "custom-wire: supports text, thinking and tool calls only; unsupported content block" };
        }
    }
    var body: std.Io.Writer.Allocating = .init(arena);
    write_body(&body.writer, input, messages.array.items) catch return error.OutOfMemory;
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    write_request(w, text_of(member(config, "base")) orelse text_of(member(input, "base")) orelse "", body.written()) catch return error.OutOfMemory;
    return .{ .ok = out.written() };
}

fn write_body(w: *std.Io.Writer, input: Value, messages: []const Value) std.Io.Writer.Error!void {
    var s: std.json.Stringify = .{ .writer = w };
    try s.beginObject();
    try s.objectField("model_key");
    try s.write(member(input, "model") orelse Value.null);
    try s.objectField("instruction");
    try s.write(member(input, "system") orelse Value.null);
    try s.objectField("dialog");
    try s.beginArray();
    for (messages) |message| {
        try s.beginObject();
        try s.objectField("speaker");
        try s.write(member(message, "role").?);
        try s.objectField("segments");
        try s.write(member(message, "content").?);
        if (member(message, "toolCallId")) |id| {
            try s.objectField("call_id");
            try s.write(id);
        }
        if (member(message, "toolName")) |name| {
            try s.objectField("function");
            try s.write(name);
        }
        try s.objectField("failed");
        const failed = member(message, "isError");
        try s.write(failed != null and failed.? == .bool and failed.?.bool);
        try s.endObject();
    }
    try s.endArray();
    try s.objectField("functions");
    try s.write(member(input, "tools") orelse Value.null);
    try s.objectField("live");
    try s.write(true);
    try s.objectField("output_limit");
    try s.write(member(input, "max_tokens") orelse Value.null);
    try s.endObject();
}

fn write_request(w: *std.Io.Writer, url: []const u8, body: []const u8) std.Io.Writer.Error!void {
    try w.writeAll("{\"url\":");
    try std.json.Stringify.encodeJsonString(url, .{}, w);
    try w.writeAll(",\"headers\":[{\"name\":\"Content-Type\",\"value\":\"application/json\"},{\"name\":\"Accept\",\"value\":\"application/x-ndjson\"}],\"body\":");
    try std.json.Stringify.encodeJsonString(body, .{}, w);
    try w.writeAll("}");
}

const RecordKind = enum { text, thinking, signature, @"error", usage, tool, done };

fn stream(arena: Allocator, input: Value) error{OutOfMemory}!Result {
    const version = member(input, "version") orelse return .{ .failed = "custom-wire: unsupported stream version" };
    if (version != .integer or version.integer != 1) return .{ .failed = "custom-wire: unsupported stream version" };
    var next_tool: i64 = 0;
    var stopped = false;
    const state = member(input, "state") orelse Value.null;
    if (state != .null) {
        const tool = count(member(state, "next_tool")) orelse return .{ .failed = "custom-wire: invalid request-owned stream state" };
        const stop = member(state, "stopped") orelse return .{ .failed = "custom-wire: invalid request-owned stream state" };
        if (stop != .bool) return .{ .failed = "custom-wire: invalid request-owned stream state" };
        next_tool = tool;
        stopped = stop.bool;
    }
    const frames = member(input, "frames") orelse return .{ .failed = "custom-wire: frames must be an array" };
    if (frames != .array) return .{ .failed = "custom-wire: frames must be an array" };
    var events: std.Io.Writer.Allocating = .init(arena);
    const w = &events.writer;
    var first = true;
    for (frames.array.items) |frame| {
        if (stopped) return .{ .failed = "custom-wire: record after terminal event" };
        const record = parse(arena, text_of(frame) orelse "") orelse return .{ .failed = "custom-wire: NDJSON record must be an object" };
        if (record != .object) return .{ .failed = "custom-wire: NDJSON record must be an object" };
        const kind_text = text_of(member(record, "kind")) orelse "nil";
        const kind = std.meta.stringToEnum(RecordKind, kind_text) orelse
            return .{ .failed = try std.fmt.allocPrint(arena, "custom-wire: unknown NDJSON record kind {s}", .{kind_text}) };
        if (!first) w.writeByte(',') catch return error.OutOfMemory;
        first = false;
        switch (kind) {
            .text, .thinking, .signature, .@"error" => {
                const value = text_of(member(record, "value")) orelse
                    return .{ .failed = try std.fmt.allocPrint(arena, "custom-wire: {s} value must be a string", .{kind_text}) };
                write_delta(w, kind_text, value) catch return error.OutOfMemory;
                if (kind == .@"error") stopped = true;
            },
            .usage => {
                const in = count(member(record, "input")) orelse return .{ .failed = "custom-wire: usage input and output must be nonnegative integers" };
                const out = count(member(record, "output")) orelse return .{ .failed = "custom-wire: usage input and output must be nonnegative integers" };
                w.print("{{\"type\":\"usage\",\"usage\":{{\"input\":{d},\"output\":{d}}}}}", .{ in, out }) catch return error.OutOfMemory;
            },
            .tool => {
                const id = text_of(member(record, "id")) orelse "";
                const name = text_of(member(record, "name")) orelse "";
                if (id.len == 0 or name.len == 0) return .{ .failed = "custom-wire: tool id and name must be strings" };
                const arguments = member(record, "arguments") orelse Value.null;
                if (arguments != .object) return .{ .failed = "custom-wire: tool arguments must be an object" };
                write_tool(w, next_tool, id, name, arguments) catch return error.OutOfMemory;
                next_tool += 1;
            },
            .done => {
                w.print("{{\"type\":\"stop\",\"delta\":\"{s}\"}}", .{if (next_tool > 0) "toolUse" else "stop"}) catch return error.OutOfMemory;
                stopped = true;
            },
        }
    }
    const final = member(input, "final");
    if (final != null and final.? == .bool and final.?.bool and !stopped) return .{ .failed = "custom-wire: stream ended without a terminal record" };
    const out = try std.fmt.allocPrint(arena, "{{\"state\":{{\"next_tool\":{d},\"stopped\":{}}},\"events\":[{s}]}}", .{ next_tool, stopped, events.written() });
    return .{ .ok = out };
}

fn write_delta(w: *std.Io.Writer, kind: []const u8, value: []const u8) std.Io.Writer.Error!void {
    try w.print("{{\"type\":\"{s}\",\"delta\":", .{kind});
    try std.json.Stringify.encodeJsonString(value, .{}, w);
    try w.writeAll("}");
}

fn write_tool(w: *std.Io.Writer, index: i64, id: []const u8, name: []const u8, arguments: Value) std.Io.Writer.Error!void {
    try w.print("{{\"type\":\"tool_start\",\"index\":{d},\"id\":", .{index});
    try std.json.Stringify.encodeJsonString(id, .{}, w);
    try w.writeAll(",\"name\":");
    try std.json.Stringify.encodeJsonString(name, .{}, w);
    try w.print("}},{{\"type\":\"tool_args\",\"index\":{d},\"delta\":", .{index});
    var args: [64 * 1024]u8 = undefined;
    var args_writer: std.Io.Writer = .fixed(&args);
    try std.json.Stringify.value(arguments, .{}, &args_writer);
    try std.json.Stringify.encodeJsonString(args_writer.buffered(), .{}, w);
    try w.writeAll("}");
}

fn parse(arena: Allocator, text: []const u8) ?Value {
    return std.json.parseFromSliceLeaky(Value, arena, text, .{}) catch null;
}

fn member(value: Value, key: []const u8) ?Value {
    if (value != .object) return null;
    return value.object.get(key);
}

fn text_of(value: ?Value) ?[]const u8 {
    const v = value orelse return null;
    return if (v == .string) v.string else null;
}

/// A nonnegative integer a JSON number holds exactly; a fraction or a negative is no count.
fn count(value: ?Value) ?i64 {
    const v = value orelse return null;
    if (v != .integer or v.integer < 0 or v.integer > JSON_INTEGER_MAX) return null;
    return v.integer;
}

fn slice(text: c.ymir_plugin_string) []const u8 {
    if (text.len == 0) return "";
    return text.data[0..@intCast(text.len)];
}

fn string(text: []const u8) c.ymir_plugin_string {
    return .{ .data = text.ptr, .len = text.len };
}
