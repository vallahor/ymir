//! The custom wire of a direct provider plugin (`wire: "custom"`, `provider_api: 1`). The host
//! owns HTTP, framing and cancellation; the plugin only builds the request and maps complete
//! frames to normalized events. Each request starts with the state `null`; each stream call
//! gets the frames since the last call and returns the next state and its events. Any invalid
//! callback output, a tool that was not offered or a stream without a terminal event fails
//! closed: no fallback parser, no retry.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const sse = @import("../providers/sse.zig");
const types = @import("../providers/types.zig");
const codec = @import("../wire/codec.zig");
const invoke_module = @import("invoke.zig");

const Plugin = invoke_module.Plugin;
const Event = types.Event;

/// The most bytes of the state a stream call returns.
pub const STATE_BYTES_MAX: u32 = 64 * 1024;
/// The most frames given to one stream call.
pub const FRAMES_PER_CALL_MAX: u32 = 256;
/// The most events of one stream call.
pub const EVENTS_PER_CALL_MAX: u32 = 4096;
/// The most headers of a request.
pub const HEADERS_MAX: u32 = 64;
/// The largest integer a JSON number holds exactly.
const JSON_INTEGER_MAX: i64 = (1 << 53) - 1;

pub const Header = struct { name: []const u8, value: []const u8 };

pub const Request = struct {
    url: []const u8,
    headers: []const Header,
    body: []const u8,
};

pub const RequestOutcome = union(enum) {
    request: Request,
    failed: []const u8,
};

/// `provider.<id>.request` with the normalized request; texts live in `arena`.
pub fn request(arena: Allocator, plugin: Plugin, provider_id: []const u8, input_json: []const u8) Allocator.Error!RequestOutcome {
    const operation = try std.fmt.allocPrint(arena, "provider.{s}.request", .{provider_id});
    const outcome = try plugin.invoke(arena, operation, input_json);
    if (outcome.is_error) return .{ .failed = outcome.text };
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, outcome.text, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .failed = "the request callback returned no JSON" },
    };
    if (root != .object) return .{ .failed = "the request callback returned no object" };
    const url = string_member(root, "url") orelse return .{ .failed = "the request has no url" };
    const body = string_member(root, "body") orelse return .{ .failed = "the request body is not a string" };
    const headers_value = root.object.get("headers") orelse return .{ .failed = "the request has no headers" };
    if (headers_value != .array or headers_value.array.items.len > HEADERS_MAX) return .{ .failed = "the request headers are not an array of at most 64" };
    const headers = try arena.alloc(Header, headers_value.array.items.len);
    for (headers_value.array.items, headers) |item, *header| {
        const name = string_member(item, "name") orelse return .{ .failed = "a header has no name" };
        const value = string_member(item, "value") orelse return .{ .failed = "a header has no value" };
        header.* = .{ .name = name, .value = value };
    }
    return .{ .request = .{ .url = url, .headers = headers, .body = body } };
}

/// The event types a stream callback returns.
const EventType = enum { text, thinking, signature, usage, tool_start, tool_args, stop, @"error" };
/// The stop reasons a `stop` event names.
const StopDelta = enum { stop, toolUse, length };

pub const Stream = struct {
    gpa: Allocator,
    plugin: Plugin,
    /// "provider.<id>.stream", owned.
    operation: []u8,
    /// The names of the offered tools: a started tool must be one of them.
    offered: []const []const u8,
    framer: sse.Framer,
    /// The state the last call returned, as JSON text.
    state: std.ArrayList(u8) = .empty,
    stopped: bool = false,

    pub fn init(gpa: Allocator, plugin: Plugin, provider_id: []const u8, framing: sse.Framing, offered: []const []const u8) Allocator.Error!Stream {
        const operation = try std.fmt.allocPrint(gpa, "provider.{s}.stream", .{provider_id});
        errdefer gpa.free(operation);
        var stream: Stream = .{ .gpa = gpa, .plugin = plugin, .operation = operation, .offered = offered, .framer = .init(framing) };
        try stream.state.appendSlice(gpa, "null");
        return stream;
    }

    pub fn deinit(stream: *Stream) void {
        stream.framer.deinit(stream.gpa);
        stream.state.deinit(stream.gpa);
        stream.gpa.free(stream.operation);
        stream.* = undefined;
    }

    /// Bytes from the transport: the complete frames go to the plugin, its events are
    /// appended to `events` (texts in `arena`). A failure is the stream's end.
    pub fn push(stream: *Stream, arena: Allocator, bytes: []const u8, events: *std.ArrayList(Event)) Allocator.Error!?[]const u8 {
        stream.framer.push(stream.gpa, bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.FrameTooLarge => return "a frame is over 8 MiB",
            error.StreamTooLarge => return "the stream is over 256 MiB",
        };
        return stream.drain(arena, false, events);
    }

    /// The end of the transport: the last frames go with `final: true`, and the stream must
    /// have ended with a stop or an error event.
    pub fn finish(stream: *Stream, arena: Allocator, events: *std.ArrayList(Event)) Allocator.Error!?[]const u8 {
        stream.framer.end();
        if (try stream.drain(arena, true, events)) |why| return why;
        if (!stream.stopped) return "the stream ended without a terminal event";
        return null;
    }

    fn drain(stream: *Stream, arena: Allocator, final: bool, events: *std.ArrayList(Event)) Allocator.Error!?[]const u8 {
        var input: std.Io.Writer.Allocating = .init(arena);
        const w = &input.writer;
        var frames: u32 = 0;
        w.print("{{\"version\":1,\"state\":{s},\"frames\":[", .{stream.state.items}) catch return error.OutOfMemory;
        while (true) {
            const frame = stream.framer.next(stream.gpa) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.FrameTooLarge => return "a frame is over 8 MiB",
                error.StreamTooLarge => return "the stream is over 256 MiB",
            } orelse break;
            if (frames == FRAMES_PER_CALL_MAX) {
                // Give the frames so far, then go on with the rest.
                w.print("],\"final\":false}}", .{}) catch return error.OutOfMemory;
                if (try stream.call(arena, input.written(), events)) |why| return why;
                input = .init(arena);
                frames = 0;
                input.writer.print("{{\"version\":1,\"state\":{s},\"frames\":[", .{stream.state.items}) catch return error.OutOfMemory;
            }
            if (frames > 0) input.writer.writeByte(',') catch return error.OutOfMemory;
            codec.write_string(&input.writer, frame) catch return error.OutOfMemory;
            frames += 1;
        }
        if (frames == 0 and !final) return null;
        input.writer.print("],\"final\":{s}}}", .{if (final) "true" else "false"}) catch return error.OutOfMemory;
        return stream.call(arena, input.written(), events);
    }

    /// One stream call: the new state and the events.
    fn call(stream: *Stream, arena: Allocator, input: []const u8, events: *std.ArrayList(Event)) Allocator.Error!?[]const u8 {
        const outcome = try stream.plugin.invoke(arena, stream.operation, input);
        if (outcome.is_error) return outcome.text;
        const root = std.json.parseFromSliceLeaky(std.json.Value, arena, outcome.text, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return "the stream callback returned no JSON",
        };
        if (root != .object) return "the stream callback returned no object";
        const state = root.object.get("state") orelse return "the stream callback returned no state";
        const state_text = std.json.Stringify.valueAlloc(arena, state, .{}) catch return error.OutOfMemory;
        if (state_text.len > STATE_BYTES_MAX) return "the stream state is over 64 KiB";
        const list = root.object.get("events") orelse return "the stream callback returned no events";
        if (list != .array or list.array.items.len > EVENTS_PER_CALL_MAX) return "the events are not an array of at most 4096";
        try events.ensureUnusedCapacity(arena, list.array.items.len);
        for (list.array.items) |item| {
            if (stream.stopped) return "an event after the terminal event";
            const event = switch (try stream.event_of(arena, item)) {
                .event => |event| event,
                .failed => |why| return why,
            };
            events.appendAssumeCapacity(event);
        }
        stream.state.clearRetainingCapacity();
        try stream.state.appendSlice(stream.gpa, state_text);
        return null;
    }

    const Decoded = union(enum) { event: Event, failed: []const u8 };

    fn event_of(stream: *Stream, arena: Allocator, item: std.json.Value) Allocator.Error!Decoded {
        const type_text = string_member(item, "type") orelse return .{ .failed = "an event has no type" };
        const kind = std.meta.stringToEnum(EventType, type_text) orelse
            return .{ .failed = try std.fmt.allocPrint(arena, "the event type {s} is unknown", .{type_text}) };
        switch (kind) {
            .text, .thinking, .signature, .@"error" => {
                const delta = string_member(item, "delta") orelse return .{ .failed = "a text event has no delta" };
                return .{ .event = switch (kind) {
                    .text => .{ .text_delta = delta },
                    .thinking => .{ .thinking_delta = delta },
                    .signature => .{ .signature = delta },
                    .@"error" => blk: {
                        stream.stopped = true;
                        break :blk .{ .@"error" = .{ .class = .fatal, .message = delta } };
                    },
                    else => unreachable,
                } };
            },
            .usage => {
                const usage = if (item == .object) item.object.get("usage") else null;
                const counts = usage orelse return .{ .failed = "a usage event has no usage" };
                const input = count_member(counts, "input") orelse return .{ .failed = "usage input is not a nonnegative integer" };
                const output = count_member(counts, "output") orelse return .{ .failed = "usage output is not a nonnegative integer" };
                return .{ .event = .{ .usage = .{ .input = input, .output = output } } };
            },
            .tool_start => {
                const index = index_member(item) orelse return .{ .failed = "a tool event has no index" };
                const id = string_member(item, "id") orelse return .{ .failed = "a tool start has no id" };
                const name = string_member(item, "name") orelse return .{ .failed = "a tool start has no name" };
                if (!is_offered(stream.offered, name)) {
                    return .{ .failed = try std.fmt.allocPrint(arena, "the tool {s} was not offered", .{name}) };
                }
                return .{ .event = .{ .tool_start = .{ .index = index, .id = id, .name = name } } };
            },
            .tool_args => {
                const index = index_member(item) orelse return .{ .failed = "a tool event has no index" };
                const delta = string_member(item, "delta") orelse return .{ .failed = "tool arguments have no delta" };
                return .{ .event = .{ .tool_args_delta = .{ .index = index, .text = delta } } };
            },
            .stop => {
                const delta = string_member(item, "delta") orelse return .{ .failed = "a stop has no delta" };
                const reason = std.meta.stringToEnum(StopDelta, delta) orelse return .{ .failed = "a stop is not stop, toolUse or length" };
                stream.stopped = true;
                return .{ .event = .{ .stop = switch (reason) {
                    .stop => .end_turn,
                    .toolUse => .tool_use,
                    .length => .length,
                } } };
            },
        }
    }
};

fn is_offered(names: []const []const u8, name: []const u8) bool {
    for (names) |known| {
        if (std.mem.eql(u8, known, name)) return true;
    }
    return false;
}

fn string_member(item: std.json.Value, key: []const u8) ?[]const u8 {
    if (item != .object) return null;
    const v = item.object.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

fn count_member(item: std.json.Value, key: []const u8) ?u64 {
    if (item != .object) return null;
    const v = item.object.get(key) orelse return null;
    if (v != .integer or v.integer < 0 or v.integer > JSON_INTEGER_MAX) return null;
    return @intCast(v.integer);
}

fn index_member(item: std.json.Value) ?u32 {
    const count = count_member(item, "index") orelse return null;
    if (count > std.math.maxInt(u32)) return null;
    return @intCast(count);
}
