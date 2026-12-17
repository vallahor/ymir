//! Known-wire callbacks. Keep transport, framing and tool execution in the host.
const std = @import("std");
const Allocator = std.mem.Allocator;
const wire = @import("custom_wire.zig");
const invoke = @import("invoke.zig");
const types = @import("../providers/types.zig");
const block_json = @import("../providers/block_json.zig");
const codec = @import("../wire/codec.zig");

pub const Entry = enum(u32) { _ };
pub const Owner = struct { entry: Entry, generation: u32 };
pub const Phase = enum { request, response, models_request, models_response };
/// Why the host or the mapping refused a hook call. Only `busy` is transient: another plugin
/// call held the host for the whole lock wait.
pub const Refusal = enum {
    busy,
    stale_generation,
    inactive,
    revoked,
    wrong_hook,
    plugin_error,
    too_large,
    mismatch,
};
/// One error per `Refusal`: the reason crosses each error return to the caller.
pub const Refused = error{
    HookBusy,
    HookStaleGeneration,
    HookInactive,
    HookRevoked,
    HookWrongHook,
    HookPluginError,
    HookTooLarge,
    HookMismatch,
};
pub const Error = Allocator.Error || Refused;

pub fn refusal(err: Refused) Refusal {
    return switch (err) {
        error.HookBusy => .busy,
        error.HookStaleGeneration => .stale_generation,
        error.HookInactive => .inactive,
        error.HookRevoked => .revoked,
        error.HookWrongHook => .wrong_hook,
        error.HookPluginError => .plugin_error,
        error.HookTooLarge => .too_large,
        error.HookMismatch => .mismatch,
    };
}
/// `RequestTooLarge`: the built body or the hook's body is over `invoke.REQUEST_BODY_BYTES_MAX`.
pub const RequestError = Error || error{RequestTooLarge};

/// The failure text of `error.RequestTooLarge`.
pub const REQUEST_TOO_LARGE = std.fmt.comptimePrint(
    "the request body is over {d} MiB",
    .{@divExact(invoke.REQUEST_BODY_BYTES_MAX, 1 << 20)},
);

/// The size class of a phase's input and output: the request holds a request body, the
/// response the answer and the request's tools.
pub fn payload_of(phase: Phase) invoke.Payload {
    return switch (phase) {
        .request, .response => .provider_call,
        .models_request, .models_response => .standard,
    };
}
pub const Link = struct {
    context: *anyopaque,
    owner: Owner,
    invoke_fn: *const fn (*anyopaque, Allocator, Owner, Phase, []const u8) Error![]const u8,

    pub fn call(
        link: Link,
        arena: Allocator,
        phase: Phase,
        input: []const u8,
    ) Error![]const u8 {
        if (input.len > payload_of(phase).bytes_max()) return error.HookTooLarge;
        return link.invoke_fn(link.context, arena, link.owner, phase, input);
    }
};

/// The request the hook maps from `built`. A built body or a mapped body over
/// `invoke.REQUEST_BODY_BYTES_MAX` is `error.RequestTooLarge`: the provider API refuses it.
pub fn request(link: Link, arena: Allocator, built: wire.Built) RequestError!wire.Request {
    if (built.body.len > invoke.REQUEST_BODY_BYTES_MAX) return error.RequestTooLarge;
    const input = try wire.input_json(arena, .{ .built = built });
    const result = try link.call(arena, .request, input);
    const mapped = switch (try wire.parse_request(arena, result)) {
        .request => |value| value,
        .failed => return error.HookMismatch,
    };
    if (mapped.body.len > invoke.REQUEST_BODY_BYTES_MAX) return error.RequestTooLarge;
    return mapped;
}

const BLOCKS_MAX = 4096;
const TOOLS_MAX = 1024;
const Role = enum { assistant };
const BlockType = enum { text, thinking, toolCall };
const Content = struct {
    type: BlockType,
    id: []const u8 = "",
    name: []const u8 = "",
};

/// Apply only tool names. Other fields already went through the host wire parser.
/// The message and the order and IDs of its calls must agree with the assembled answer.
pub fn response(
    link: Link,
    arena: Allocator,
    blocks: []types.Block,
    tools: []const types.ToolSchema,
) Error!void {
    if (blocks.len > BLOCKS_MAX or tools.len > TOOLS_MAX) return error.HookTooLarge;
    const input = try response_input(arena, blocks, tools);
    const result = try link.call(arena, .response, input);
    const Message = struct { role: Role, content: []const Content };
    const mapped = std.json.parseFromSliceLeaky(Message, arena, result, .{
        .ignore_unknown_fields = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.HookMismatch,
    };
    if (mapped.content.len != blocks.len) return error.HookMismatch;
    for (blocks, mapped.content) |*block, content| switch (block.*) {
        .text => if (content.type != .text) return error.HookMismatch,
        .thinking, .redacted_thinking => if (content.type != .thinking)
            return error.HookMismatch,
        .tool_call => |*tool| {
            if (content.type != .toolCall) return error.HookMismatch;
            if (!std.mem.eql(u8, content.id, tool.id)) return error.HookMismatch;
            if (std.mem.eql(u8, content.name, tool.name)) continue;
            for (tools) |offered| {
                if (!std.mem.eql(u8, offered.name, content.name)) continue;
                tool.name = offered.name;
                break;
            } else return error.HookMismatch;
        },
        .tool_result,
        .image,
        .skill_text,
        .tool_addition,
        .tool_removal,
        .compaction,
        => return error.HookMismatch,
    };
}

fn response_input(
    arena: Allocator,
    blocks: []const types.Block,
    tools: []const types.ToolSchema,
) Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    write_response(&out.writer, blocks, tools) catch return error.OutOfMemory;
    if (out.written().len > payload_of(.response).bytes_max()) return error.HookTooLarge;
    return out.written();
}

fn write_response(
    out: *std.Io.Writer,
    blocks: []const types.Block,
    tools: []const types.ToolSchema,
) std.Io.Writer.Error!void {
    try out.writeAll("{\"message\":{\"role\":\"assistant\",\"content\":[");
    for (blocks, 0..) |block, index| {
        if (index > 0) try out.writeByte(',');
        try block_json.write_block(out, block);
    }
    try out.writeAll("]},\"tools\":[");
    for (tools, 0..) |tool, index| {
        if (index > 0) try out.writeByte(',');
        try out.writeAll("{\"name\":");
        try codec.write_string(out, tool.name);
        try out.writeAll(",\"description\":");
        try codec.write_string(out, tool.description);
        try out.print(",\"parameters\":{s}}}", .{tool.schema});
    }
    try out.writeAll("]}");
}
