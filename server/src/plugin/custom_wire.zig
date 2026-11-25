//! The custom wire of a direct provider plugin (`wire: "custom"`, `provider_api: 1`). The host
//! owns HTTP, framing and cancellation; the plugin only builds the request and maps complete
//! frames to normalized events. Each request starts with the state `null`; each stream call
//! gets the frames since the last call and returns the next state and its events. Any invalid
//! callback output, a tool that was not offered or a stream without a terminal event fails
//! closed: no fallback parser, no retry.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Framer = @import("../providers/sse.zig");
const types = @import("../providers/types.zig");
const codec = @import("../wire/codec.zig");
const Plugin = @import("invoke.zig");
const descriptor_module = @import("descriptor.zig");
const Event = types.Event;

/// The most bytes of the state a stream call returns.
pub const STATE_BYTES_MAX: u32 = 64 * 1024;
/// The most frames given to one stream call.
pub const FRAMES_PER_CALL_MAX: u32 = 32;
/// The most frame bytes of one stream call; a larger frame goes alone.
pub const BATCH_BYTES_MAX: u32 = 64 * 1024;
/// The most transport bytes of one stream.
pub const STREAM_BYTES_MAX: u32 = 16 * 1024 * 1024;
/// The most events of one stream call.
pub const EVENTS_PER_CALL_MAX: u32 = 4096;
/// The most headers of a request.
pub const HEADERS_MAX: u32 = 64;
/// The largest integer a JSON number holds exactly.
const JSON_INTEGER_MAX: i64 = (1 << 53) - 1;

pub const Header = std.http.Header;

/// Why a stream fails: a transport limit, or invalid output of the stream callback.
pub const StreamError = error{
    FrameTooLarge,
    StreamTooLarge,
    TerminalMissing,
    CallbackFailed,
    NoJson,
    NoObject,
    NoState,
    StateTooLarge,
    NoEvents,
    EventsInvalid,
    EventAfterStop,
    EventInvalid,
};

/// The detail of a stream failure.
pub const Diagnostics = struct {
    /// The plugin's error text (`CallbackFailed`) or the reason an event is invalid
    /// (`EventInvalid`).
    message: []const u8 = "",
};

/// The failure line of `err`.
pub fn describe(err: StreamError, diagnostics: Diagnostics) []const u8 {
    return switch (err) {
        error.FrameTooLarge => "a frame is over 8 MiB",
        error.StreamTooLarge => "custom provider transport exceeds total byte limit",
        error.TerminalMissing => "the stream ended without a terminal event",
        error.CallbackFailed, error.EventInvalid => diagnostics.message,
        error.NoJson => "the stream callback returned no JSON",
        error.NoObject => "the stream callback returned no object",
        error.NoState => "the stream callback returned no state",
        error.StateTooLarge => "the stream state is over 64 KiB",
        error.NoEvents => "the stream callback returned no events",
        error.EventsInvalid => "the events are not an array of at most 4096",
        error.EventAfterStop => "an event after the terminal event",
    };
}

pub const Request = struct {
    url: []const u8,
    headers: []const Header,
    body: []const u8,
};

pub const RequestOutcome = union(enum) {
    request: Request,
    failed: []const u8,
};

/// The input of `provider.<id>.request` on wire `openai`, `responses` or `anthropic`: the
/// request the host built for that wire, with the model and the credential.
pub const Built = struct {
    url: []const u8,
    headers: []const Header,
    body: []const u8,
    model: []const u8,
    credential: []const u8,
};

/// The input on wire `custom`: the normalized request (the provider SDK's `Request`, version 1).
pub const Normalized = struct {
    base: []const u8,
    model: []const u8,
    credential: []const u8,
    system: []const u8,
    /// Each message as its normalized JSON text.
    messages: []const []const u8,
    tools: []const types.ToolSchema,
    max_tokens: u32,
    thinking: []const u8,
};

/// The input of `provider.<id>.request`. Its form follows the provider's wire (`input_kind`);
/// the output is the same `Request` for both.
pub const RequestInput = union(enum) { built: Built, normalized: Normalized };

/// The input form of a provider on `wire`.
pub fn input_kind(wire: descriptor_module.Wire) std.meta.Tag(RequestInput) {
    return switch (wire) {
        .anthropic, .responses, .openai => .built,
        .custom => .normalized,
    };
}

/// The JSON text of `input`, in `arena`.
pub fn input_json(arena: Allocator, input: RequestInput) Allocator.Error![]const u8 {
    switch (input) {
        .built => |built| return std.json.Stringify.valueAlloc(arena, built, .{}),
        .normalized => |normalized| {
            var out: std.Io.Writer.Allocating = .init(arena);
            write_normalized(&out.writer, normalized) catch return error.OutOfMemory;
            return out.written();
        },
    }
}

fn write_normalized(w: *std.Io.Writer, normalized: Normalized) std.Io.Writer.Error!void {
    try w.writeAll("{\"version\":1,\"base\":");
    try codec.write_string(w, normalized.base);
    try w.writeAll(",\"model\":");
    try codec.write_string(w, normalized.model);
    try w.writeAll(",\"credential\":");
    try codec.write_string(w, normalized.credential);
    try w.writeAll(",\"system\":");
    try codec.write_string(w, normalized.system);
    try w.writeAll(",\"messages\":[");
    for (normalized.messages, 0..) |message, index| {
        if (index > 0) try w.writeByte(',');
        try w.writeAll(message);
    }
    try w.writeAll("],\"tools\":[");
    for (normalized.tools, 0..) |tool, index| {
        if (index > 0) try w.writeByte(',');
        try w.writeAll("{\"name\":");
        try codec.write_string(w, tool.name);
        try w.writeAll(",\"description\":");
        try codec.write_string(w, tool.description);
        try w.print(",\"schema\":{s}}}", .{tool.schema});
    }
    try w.print("],\"max_tokens\":{d},\"thinking\":", .{normalized.max_tokens});
    try codec.write_string(w, normalized.thinking);
    try w.writeByte('}');
}

/// `provider.<id>.request` with `input`; texts live in `arena`. The url must be http or
/// https; a header name must be nonempty, with no CR, LF or colon, and a value has no CR or
/// LF. Input and output are each at most 1 MiB.
pub fn request(
    arena: Allocator,
    plugin: Plugin,
    provider_id: []const u8,
    input: RequestInput,
) Allocator.Error!RequestOutcome {
    const operation = try arena.print("provider.{s}.request", .{provider_id});
    const outcome = try plugin.invoke(arena, operation, try input_json(arena, input));
    if (outcome.is_error) return .{ .failed = outcome.text };
    if (outcome.text.len > Plugin.PAYLOAD_BYTES_MAX)
        return .{ .failed = "the request callback output is over 1 MiB" };
    return parse_request(arena, outcome.text);
}

/// The request of a request callback's `output`. The caller bounds the output's size.
pub fn parse_request(arena: Allocator, output: []const u8) Allocator.Error!RequestOutcome {
    const root = std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        output,
        .{},
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .failed = "the request callback returned no JSON" },
    };
    if (root != .object) return .{ .failed = "the request callback returned no object" };
    const url = string_member(root, "url") orelse return .{ .failed = "the request has no url" };
    if (!std.mem.startsWith(u8, url, "http://") and !std.mem.startsWith(u8, url, "https://"))
        return .{ .failed = "the request url is not http or https" };
    const body = string_member(
        root,
        "body",
    ) orelse return .{ .failed = "the request body is not a string" };
    const headers_value = root.object.get(
        "headers",
    ) orelse return .{ .failed = "the request has no headers" };
    if (headers_value != .array or headers_value.array.items.len > HEADERS_MAX)
        return .{ .failed = "the request headers are not an array of at most 64" };
    const headers = try arena.alloc(Header, headers_value.array.items.len);
    for (headers_value.array.items, headers) |item, *header| {
        const name = string_member(
            item,
            "name",
        ) orelse return .{ .failed = "a header has no name" };
        const value = string_member(
            item,
            "value",
        ) orelse return .{ .failed = "a header has no value" };
        if (name.len == 0 or std.mem.findAny(u8, name, "\r\n:") != null)
            return .{ .failed = "a header name is empty or holds CR, LF or a colon" };
        if (std.mem.findAny(u8, value, "\r\n") != null)
            return .{ .failed = "a header value holds CR or LF" };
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
    framer: Framer,
    /// The state the last call returned, as JSON text.
    state: std.ArrayList(u8) = .empty,
    stopped: bool = false,
    /// The transport bytes so far, at most `STREAM_BYTES_MAX`.
    bytes: u32 = 0,

    pub fn init(
        gpa: Allocator,
        plugin: Plugin,
        provider_id: []const u8,
        framing: Framer.Framing,
        offered: []const []const u8,
    ) Allocator.Error!Stream {
        const operation = try gpa.print("provider.{s}.stream", .{provider_id});
        errdefer gpa.free(operation);
        var stream: Stream = .{
            .gpa = gpa,
            .plugin = plugin,
            .operation = operation,
            .offered = offered,
            .framer = .init(framing),
        };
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
    /// appended to `events` (texts in `arena`). A failure is the stream's end; `diagnostics`
    /// gets its detail.
    pub fn push(
        stream: *Stream,
        arena: Allocator,
        bytes: []const u8,
        events: *std.ArrayList(Event),
        diagnostics: ?*Diagnostics,
    ) (StreamError || Allocator.Error)!void {
        if (bytes.len > STREAM_BYTES_MAX - stream.bytes) return error.StreamTooLarge;
        stream.bytes += @intCast(bytes.len);
        try stream.framer.push(stream.gpa, bytes);
        return stream.drain(arena, false, events, diagnostics);
    }

    /// The end of the transport: the last frames go with `final: true`, and the stream must
    /// have ended with a stop or an error event.
    pub fn finish(
        stream: *Stream,
        arena: Allocator,
        events: *std.ArrayList(Event),
        diagnostics: ?*Diagnostics,
    ) (StreamError || Allocator.Error)!void {
        stream.framer.end();
        try stream.drain(arena, true, events, diagnostics);
        if (!stream.stopped) return error.TerminalMissing;
    }

    fn drain(
        stream: *Stream,
        arena: Allocator,
        final: bool,
        events: *std.ArrayList(Event),
        diagnostics: ?*Diagnostics,
    ) (StreamError || Allocator.Error)!void {
        assert(stream.state.items.len > 0);
        assert(stream.state.items.len <= STATE_BYTES_MAX);
        var input: std.Io.Writer.Allocating = .init(arena);
        var frames: u32 = 0;
        // The frame bytes of the call, before quoting.
        var batch_bytes: usize = 0;
        try open_input(&input.writer, stream.state.items);
        // Each frame uses buffered input, or consumes the one pending frame at end of input.
        while (try stream.framer.next(stream.gpa)) |frame| {
            if (frames == FRAMES_PER_CALL_MAX or
                (frames > 0 and batch_bytes + frame.len > BATCH_BYTES_MAX))
            {
                // Give the frames so far, then go on with the rest.
                input.writer.print("],\"final\":false}}", .{}) catch return error.OutOfMemory;
                try stream.call(arena, input.written(), events, diagnostics);
                input = .init(arena);
                frames = 0;
                batch_bytes = 0;
                try open_input(&input.writer, stream.state.items);
            }
            if (frames > 0) input.writer.writeByte(',') catch return error.OutOfMemory;
            codec.write_string(&input.writer, frame) catch return error.OutOfMemory;
            frames += 1;
            batch_bytes += frame.len;
        }
        assert(frames <= FRAMES_PER_CALL_MAX);
        if (frames == 0 and !final) return;
        input.writer.print("],\"final\":{s}}}", .{if (final)
            "true"
        else
            "false"}) catch return error.OutOfMemory;
        return stream.call(arena, input.written(), events, diagnostics);
    }

    fn open_input(w: *std.Io.Writer, state: []const u8) Allocator.Error!void {
        w.print(
            "{{\"version\":1,\"state\":{s},\"frames\":[",
            .{state},
        ) catch return error.OutOfMemory;
    }

    /// One stream call: the new state and the events.
    fn call(
        stream: *Stream,
        arena: Allocator,
        input: []const u8,
        events: *std.ArrayList(Event),
        diagnostics: ?*Diagnostics,
    ) (StreamError || Allocator.Error)!void {
        const outcome = try stream.plugin.invoke(arena, stream.operation, input);
        if (outcome.is_error) return refuse(diagnostics, outcome.text, error.CallbackFailed);
        const root = std.json.parseFromSliceLeaky(
            std.json.Value,
            arena,
            outcome.text,
            .{},
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.NoJson,
        };
        if (root != .object) return error.NoObject;
        const state = root.object.get("state") orelse return error.NoState;
        const state_text = std.json.Stringify.valueAlloc(
            arena,
            state,
            .{},
        ) catch return error.OutOfMemory;
        if (state_text.len > STATE_BYTES_MAX) return error.StateTooLarge;
        const list = root.object.get("events") orelse return error.NoEvents;
        if (list != .array or list.array.items.len > EVENTS_PER_CALL_MAX)
            return error.EventsInvalid;
        const initial_count = events.items.len;
        try events.ensureUnusedCapacity(arena, list.array.items.len);
        for (list.array.items) |item| {
            if (stream.stopped) return error.EventAfterStop;
            const event = switch (try stream.event_of(arena, item)) {
                .event => |event| event,
                .failed => |why| return refuse(diagnostics, why, error.EventInvalid),
            };
            assert(events.items.len < events.capacity);
            events.appendAssumeCapacity(event);
        }
        assert(events.items.len - initial_count == list.array.items.len);
        stream.state.clearRetainingCapacity();
        try stream.state.appendSlice(stream.gpa, state_text);
    }

    fn refuse(diagnostics: ?*Diagnostics, message: []const u8, err: StreamError) StreamError {
        if (diagnostics) |out| out.message = message;
        return err;
    }

    const Decoded = union(enum) { event: Event, failed: []const u8 };

    fn event_of(stream: *Stream, arena: Allocator, item: std.json.Value) Allocator.Error!Decoded {
        const type_text = string_member(
            item,
            "type",
        ) orelse return .{ .failed = "an event has no type" };
        const kind = std.meta.stringToEnum(EventType, type_text) orelse
            return .{ .failed = try arena.print("the event type {s} is unknown", .{type_text}) };
        switch (kind) {
            .text, .thinking, .signature, .@"error" => {
                const delta = string_member(
                    item,
                    "delta",
                ) orelse return .{ .failed = "a text event has no delta" };
                return .{ .event = switch (kind) {
                    .text => .{ .text_delta = delta },
                    .thinking => .{ .thinking_delta = delta },
                    .signature => .{ .signature = delta },
                    .@"error" => blk: {
                        stream.stopped = true;
                        break :blk .{ .@"error" = .{ .class = .permanent, .message = delta } };
                    },
                    else => unreachable,
                } };
            },
            .usage => {
                const usage = if (item == .object) item.object.get("usage") else null;
                const counts = usage orelse return .{ .failed = "a usage event has no usage" };
                const input = count_member(
                    counts,
                    "input",
                ) orelse return .{ .failed = "usage input is not a nonnegative integer" };
                const output = count_member(
                    counts,
                    "output",
                ) orelse return .{ .failed = "usage output is not a nonnegative integer" };
                return .{ .event = .{ .usage = .{ .input = input, .output = output } } };
            },
            .tool_start => {
                const index = index_member(
                    item,
                ) orelse return .{ .failed = "a tool event has no index" };
                const id = string_member(
                    item,
                    "id",
                ) orelse return .{ .failed = "a tool start has no id" };
                const name = string_member(
                    item,
                    "name",
                ) orelse return .{ .failed = "a tool start has no name" };
                if (!is_offered(stream.offered, name)) {
                    return .{ .failed = try arena.print("the tool {s} was not offered", .{name}) };
                }
                return .{ .event = .{ .tool_start = .{ .index = index, .id = id, .name = name } } };
            },
            .tool_args => {
                const index = index_member(
                    item,
                ) orelse return .{ .failed = "a tool event has no index" };
                const delta = string_member(
                    item,
                    "delta",
                ) orelse return .{ .failed = "tool arguments have no delta" };
                return .{ .event = .{ .tool_args_delta = .{ .index = index, .text = delta } } };
            },
            .stop => {
                const delta = string_member(
                    item,
                    "delta",
                ) orelse return .{ .failed = "a stop has no delta" };
                const reason = std.meta.stringToEnum(
                    StopDelta,
                    delta,
                ) orelse return .{ .failed = "a stop is not stop, toolUse or length" };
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
