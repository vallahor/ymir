//! The OpenAI Responses wire (the reasoning models and the ChatGPT login).

const std = @import("std");
const assert = std.debug.assert;
const types = @import("types.zig");
const stream = @import("stream.zig");
const descriptor_mod = @import("descriptor.zig");
const codec = @import("../wire/codec.zig");
const recover = @import("recover.zig");
const Document = @import("../wire/document.zig");
const members = @import("../wire/members.zig");

const Request = types.Request;
const Descriptor = descriptor_mod.Descriptor;
const Writer = std.Io.Writer;

pub const INSTRUCTIONS_DEFAULT = "You are a helpful assistant.";

/// The models that go on this wire on an OpenAI route.
pub fn model_on_wire(model: []const u8) bool {
    const bare = if (std.mem.findLast(u8, model, "/")) |slash|
        model[slash + 1 ..]
    else
        model;
    const prefixes = [_][]const u8{ "gpt-5", "gpt-6", "codex-", "o1", "o3", "o4" };
    for (prefixes) |prefix| {
        if (types.canonical_model_starts_with(bare, prefix)) return true;
    }
    return false;
}

/// Supported reasoning effort range and `off` policy for a Responses model.
pub const ReasoningCaps = struct {
    efforts: types.EffortSet,
    default_effort: types.Effort,
    lowest_effort: types.Effort,
    highest_effort: types.Effort,
    allows_off: bool,
};

/// Closed input set of user or wire effort strings before model clamping.
pub const EffortInput = enum { none, off, minimal, low, medium, high, xhigh, max };

/// Resolved wire representation of the `reasoning` object on Responses.
pub const ReasoningWire = union(enum) {
    /// Omit `reasoning` completely (only valid when the model family allows thinking off).
    omit,
    /// Emit `{"summary":"auto"}` so the server applies its default reasoning effort.
    summary_auto,
    /// Emit `{"effort":"<level>","summary":"auto"}`.
    effort: types.Effort,
};

fn lowest_effort_of(efforts: types.EffortSet) types.Effort {
    for ([_]types.Effort{ .low, .medium, .high, .xhigh }) |level| {
        if (efforts.contains(level)) return level;
    }
    return .low;
}

fn highest_effort_of(efforts: types.EffortSet) types.Effort {
    for ([_]types.Effort{ .xhigh, .high, .medium, .low }) |level| {
        if (efforts.contains(level)) return level;
    }
    return .xhigh;
}

/// Reasoning capabilities for `model` on the Responses wire.
pub fn reasoning_caps(model: []const u8) ReasoningCaps {
    const policy = types.ModelFamily.parse(model).reasoning_policy();
    return .{
        .efforts = policy.efforts,
        .default_effort = policy.default_effort,
        .lowest_effort = lowest_effort_of(policy.efforts),
        .highest_effort = highest_effort_of(policy.efforts),
        .allows_off = policy.allows_off(),
    };
}

/// Clamps `effort` to the supported effort range of `model`.
pub fn clamp_effort(model: []const u8, effort: types.Effort) types.Effort {
    const caps = reasoning_caps(model);
    if (@backingInt(effort) < @backingInt(caps.lowest_effort)) return caps.lowest_effort;
    if (@backingInt(effort) > @backingInt(caps.highest_effort)) return caps.highest_effort;
    return effort;
}

/// Clamps a requested effort input for `model`. Reasoning-required families such as
/// `gpt-6.3-astra` reject `none`/`minimal` and clamp `off`/`none`/`minimal` to `lowest_effort`.
pub fn clamp_effort_input(model: []const u8, input: EffortInput) ?types.Effort {
    const caps = reasoning_caps(model);
    return switch (input) {
        .none, .off => if (caps.allows_off) null else caps.lowest_effort,
        .minimal => caps.lowest_effort,
        .low => clamp_effort(model, .low),
        .medium => clamp_effort(model, .medium),
        .high => clamp_effort(model, .high),
        .xhigh => clamp_effort(model, .xhigh),
        .max => caps.highest_effort,
    };
}

/// Parses and clamps a raw effort label for `model`. Unknown labels fail with `InvalidEffort`.
pub fn parse_effort_input(model: []const u8, raw: []const u8) error{InvalidEffort}!?types.Effort {
    var lower_buf: [16]u8 = undefined;
    if (raw.len == 0 or raw.len > lower_buf.len) return error.InvalidEffort;
    const lower = lower_buf[0..raw.len];
    std.ascii.lowerString(lower, raw);
    const input = std.meta.stringToEnum(EffortInput, lower) orelse return error.InvalidEffort;
    return clamp_effort_input(model, input);
}

/// Resolves what `build_body` writes for `reasoning`, clamping thinking `off` on
/// reasoning-required families such as `gpt-6.3-astra` instead of dropping reasoning.
pub fn resolve_reasoning(
    model: []const u8,
    thinking: types.ThinkingMode,
    effort: ?types.Effort,
) ReasoningWire {
    const caps = reasoning_caps(model);
    return switch (thinking) {
        .off => if (caps.allows_off) .omit else .{ .effort = caps.lowest_effort },
        .adaptive => if (effort) |level|
            .{ .effort = clamp_effort(model, level) }
        else
            .summary_auto,
    };
}

/// Extracts the returned model id from a Responses event or response object, if present.
pub fn response_model(doc: *const Document) ?[]const u8 {
    if (doc.tag(.root) != .object) return null;
    const nested = stream.string(doc, stream.get(doc, stream.get(doc, .root, "response"), "model"));
    if (nested.len > 0) return nested;
    const top = stream.string(doc, stream.get(doc, .root, "model"));
    return if (top.len > 0) top else null;
}

/// Compares the model id in a Responses payload against `requested` using canonical rules.
pub fn check_response_model(requested: []const u8, doc: *const Document) types.ModelComparison {
    return types.compare_model_id(requested, response_model(doc) orelse "");
}

pub const BuildError = Writer.Error || std.mem.Allocator.Error;

pub fn build_body(
    w: *Writer,
    scratch: std.mem.Allocator,
    request: *const Request,
    descriptor: *const Descriptor,
) BuildError!void {
    try w.writeAll("{\"model\":");
    try codec.write_string(w, request.model);
    try w.writeAll(",\"stream\":true,\"store\":false,\"instructions\":\"");
    if (request.system.is_empty()) {
        try w.writeAll(INSTRUCTIONS_DEFAULT);
    } else {
        try codec.write_string_inner(w, request.system.head);
        try codec.write_string_inner(w, request.system.tail);
    }
    try w.writeAll("\",\"input\":[");
    const target = types.Producer.from_parts(descriptor.id, request.model);
    var count: u32 = 0;
    for (request.messages, 0..) |message, msg_idx| {
        for (message.blocks) |block| {
            try write_item(
                w,
                scratch,
                request.messages,
                msg_idx,
                message.role,
                message.mid_system,
                message.producer,
                target,
                block,
                &count,
            );
        }
    }
    try w.writeAll("],\"tools\":[");
    for (request.tools, 0..) |tool, index| {
        if (index > 0) try w.writeByte(',');
        try w.writeAll("{\"type\":\"function\",\"name\":");
        try codec.write_string(w, tool.name);
        try w.writeAll(",\"description\":");
        try codec.write_string(w, tool.description);
        try w.writeAll(",\"parameters\":");
        try w.writeAll(tool.schema);
        try w.writeAll(",\"strict\":false}");
    }
    try w.writeAll("],\"tool_choice\":\"auto\",\"parallel_tool_calls\":true,\"include\":[\"reaso" ++
        "ning.encrypted_content\"]");
    if (request.cache_key.len > 0 and !descriptor.quirks.no_cache_key) {
        // One session's turns reach one cache.
        try w.writeAll(",\"prompt_cache_key\":");
        try codec.write_string(w, request.cache_key);
    }
    if (!descriptor.quirks.no_max_output) {
        if (request.max_output) |max_output|
            try w.print(",\"max_output_tokens\":{d}", .{max_output});
    }
    if (request.speed == .fast and !descriptor.quirks.no_fast_mode) {
        try w.writeAll(",\"service_tier\":\"priority\"");
    }
    if (request.context_management.responses_compact_threshold > 0 and
        !descriptor.quirks.no_context_management)
    {
        try w.print(
            ",\"context_management\":[{{\"type\":\"compaction\",\"compact_threshold\":{d}}}]",
            .{request.context_management.responses_compact_threshold},
        );
    }
    switch (resolve_reasoning(request.model, request.thinking, request.effort)) {
        .omit => {},
        .summary_auto => try w.writeAll(",\"reasoning\":{\"summary\":\"auto\"}"),
        .effort => |level| try w.print(
            ",\"reasoning\":{{\"effort\":\"{t}\",\"summary\":\"auto\"}}",
            .{level},
        ),
    }
    try w.writeByte('}');
}

pub const WsCreateOptions = struct {
    stream_id: []const u8 = "main",
    previous_response_id: []const u8 = "",
    input_from: usize = 0,
    generate: bool = true,
};

/// Writes a `response.create` client event JSON frame for OpenAI Responses WebSocket v2.
/// Omits transport-specific HTTP fields (`stream`, `background`), supports incremental `input`
/// via `input_from` + `previous_response_id`, and supports `generate: false` prewarm.
pub fn build_ws_create_body(
    w: *Writer,
    scratch: std.mem.Allocator,
    request: *const Request,
    descriptor: *const Descriptor,
    opts: WsCreateOptions,
) BuildError!void {
    try w.writeAll("{\"type\":\"response.create\",\"stream_id\":");
    try codec.write_string(w, opts.stream_id);
    try w.writeAll(",\"model\":");
    try codec.write_string(w, request.model);
    try w.writeAll(",\"store\":false");
    if (!opts.generate) try w.writeAll(",\"generate\":false");
    if (opts.previous_response_id.len > 0) {
        try w.writeAll(",\"previous_response_id\":");
        try codec.write_string(w, opts.previous_response_id);
    }
    try w.writeAll(",\"instructions\":\"");
    if (request.system.is_empty()) {
        try w.writeAll(INSTRUCTIONS_DEFAULT);
    } else {
        try codec.write_string_inner(w, request.system.head);
        try codec.write_string_inner(w, request.system.tail);
    }
    try w.writeAll("\",\"input\":[");
    const target = types.Producer.from_parts(descriptor.id, request.model);
    var count: u32 = 0;
    const from = @min(opts.input_from, request.messages.len);
    for (request.messages[from..], from..) |message, msg_idx| {
        for (message.blocks) |block| {
            try write_item(
                w,
                scratch,
                request.messages,
                msg_idx,
                message.role,
                message.mid_system,
                message.producer,
                target,
                block,
                &count,
            );
        }
    }
    try w.writeAll("],\"tools\":[");
    for (request.tools, 0..) |tool, index| {
        if (index > 0) try w.writeByte(',');
        try w.writeAll("{\"type\":\"function\",\"name\":");
        try codec.write_string(w, tool.name);
        try w.writeAll(",\"description\":");
        try codec.write_string(w, tool.description);
        try w.writeAll(",\"parameters\":");
        try w.writeAll(tool.schema);
        try w.writeAll(",\"strict\":false}");
    }
    try w.writeAll("],\"tool_choice\":\"auto\",\"parallel_tool_calls\":true,\"include\":[\"reaso" ++
        "ning.encrypted_content\"]");
    if (request.cache_key.len > 0 and !descriptor.quirks.no_cache_key) {
        try w.writeAll(",\"prompt_cache_key\":");
        try codec.write_string(w, request.cache_key);
    }
    if (!descriptor.quirks.no_max_output) {
        if (request.max_output) |max_output|
            try w.print(",\"max_output_tokens\":{d}", .{max_output});
    }
    if (request.speed == .fast and !descriptor.quirks.no_fast_mode) {
        try w.writeAll(",\"service_tier\":\"priority\"");
    }
    if (request.context_management.responses_compact_threshold > 0 and
        !descriptor.quirks.no_context_management)
    {
        try w.print(
            ",\"context_management\":[{{\"type\":\"compaction\",\"compact_threshold\":{d}}}]",
            .{request.context_management.responses_compact_threshold},
        );
    }
    switch (resolve_reasoning(request.model, request.thinking, request.effort)) {
        .omit => {},
        .summary_auto => try w.writeAll(",\"reasoning\":{\"summary\":\"auto\"}"),
        .effort => |level| try w.print(
            ",\"reasoning\":{{\"effort\":\"{t}\",\"summary\":\"auto\"}}",
            .{level},
        ),
    }
    try w.writeByte('}');
}

/// Writes the request body for standalone `POST /responses/compact`
/// (stateless, no `stream`/`store`).
pub fn build_compact_body(
    w: *Writer,
    scratch: std.mem.Allocator,
    request: *const Request,
    descriptor: *const Descriptor,
) BuildError!void {
    try w.writeAll("{\"model\":");
    try codec.write_string(w, request.model);
    if (!request.system.is_empty()) {
        try w.writeAll(",\"instructions\":\"");
        try codec.write_string_inner(w, request.system.head);
        try codec.write_string_inner(w, request.system.tail);
        try w.writeByte('"');
    }
    try w.writeAll(",\"input\":[");
    const target = types.Producer.from_parts(descriptor.id, request.model);
    var count: u32 = 0;
    for (request.messages, 0..) |message, msg_idx| {
        for (message.blocks) |block| {
            try write_item(
                w,
                scratch,
                request.messages,
                msg_idx,
                message.role,
                message.mid_system,
                message.producer,
                target,
                block,
                &count,
            );
        }
    }
    try w.writeAll("]}");
}

pub const CompactResponse = struct {
    id: []const u8 = "",
    blocks: []const types.Block = &.{},
};

/// Parses a `POST /responses/compact` JSON response into `types.Block` items, preserving opaque
/// `type: "compaction"` items verbatim in `.compaction.signature` for replay into the next `input`.
pub fn parse_compact_response(
    arena: std.mem.Allocator,
    body: []const u8,
) error{ OutOfMemory, InvalidJson }!CompactResponse {
    const trimmed = std.mem.trim(u8, body, " \t\r\n");
    var doc = Document.parse(arena, trimmed) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidJson,
    };
    defer doc.deinit(arena);
    if (doc.tag(.root) != .object) return error.InvalidJson;
    const id = try arena.dupe(u8, stream.string(&doc, stream.get(&doc, .root, "id")));
    const output = stream.get(&doc, .root, "output") orelse return .{ .id = id };
    if (doc.tag(output) != .array) return error.InvalidJson;
    var list: std.ArrayList(types.Block) = .empty;
    const CompactItemKind = enum { compaction, message };
    for (0..doc.len(output)) |idx| {
        const item = doc.element(output, @intCast(idx));
        if (doc.tag(item) != .object) continue;
        const kind_str = stream.string(&doc, stream.get(&doc, item, "type"));
        const item_kind = std.meta.stringToEnum(CompactItemKind, kind_str) orelse continue;
        switch (item_kind) {
            .compaction => {
                const encrypted = stream.string(
                    &doc,
                    stream.get(&doc, item, "encrypted_content"),
                );
                const item_id = stream.string(&doc, stream.get(&doc, item, "id"));
                var raw: std.Io.Writer.Allocating = .init(arena);
                raw.writer.writeAll("{\"type\":\"compaction\"") catch return error.OutOfMemory;
                if (item_id.len > 0) {
                    raw.writer.writeAll(",\"id\":") catch return error.OutOfMemory;
                    codec.write_string(&raw.writer, item_id) catch return error.OutOfMemory;
                }
                raw.writer.writeAll(",\"encrypted_content\":") catch return error.OutOfMemory;
                codec.write_string(&raw.writer, encrypted) catch return error.OutOfMemory;
                raw.writer.writeByte('}') catch return error.OutOfMemory;
                try list.append(arena, .{ .compaction = .{
                    .content = "",
                    .signature = raw.written(),
                } });
            },
            .message => {
                const content = stream.get(&doc, item, "content") orelse continue;
                if (doc.tag(content) != .array) continue;
                for (0..doc.len(content)) |ci| {
                    const part = doc.element(content, @intCast(ci));
                    const txt = stream.string(&doc, stream.get(&doc, part, "text"));
                    if (txt.len > 0) {
                        try list.append(arena, .{ .text = try arena.dupe(u8, txt) });
                    }
                }
            },
        }
    }
    return .{ .id = id, .blocks = list.items };
}

fn separator(w: *Writer, count: *u32) Writer.Error!void {
    if (count.* > 0) try w.writeByte(',');
    count.* += 1;
}

fn write_data_url(w: *Writer, image: types.Image) Writer.Error!void {
    try w.writeAll("\"data:");
    try codec.write_string_inner(w, image.media_type);
    try w.writeAll(";base64,");
    try codec.write_string_inner(w, image.data);
    try w.writeByte('"');
}

/// Whether the signature is the provider's reasoning item (an object of type `reasoning`).
fn reasoning_item(scratch: std.mem.Allocator, signature: []const u8) std.mem.Allocator.Error!bool {
    var doc = Document.parse(scratch, signature) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    defer doc.deinit(scratch);
    return std.meta.stringToEnum(
        ItemKind,
        stream.string(&doc, stream.get(&doc, .root, "type")),
    ) == .reasoning;
}
fn tool_removed_later(messages: []const types.Message, after: usize, name: []const u8) bool {
    for (messages[after + 1 ..]) |msg| {
        if (!msg.mid_system) continue;
        for (msg.blocks) |b| {
            if (b == .tool_removal and std.mem.eql(u8, b.tool_removal, name)) return true;
        }
    }
    return false;
}

fn write_item(
    w: *Writer,
    scratch: std.mem.Allocator,
    all_messages: []const types.Message,
    msg_idx: usize,
    role: types.Role,
    mid_system: bool,
    producer: types.Producer,
    target: types.Producer,
    block: types.Block,
    count: *u32,
) BuildError!void {
    switch (block.wire_text()) {
        .skill_text => unreachable,
        .thinking => |thinking| {
            if (role != .assistant or !producer.compatible_for(target) or
                !try reasoning_item(scratch, thinking.signature)) return;
            try separator(w, count);
            try w.writeAll(std.mem.trim(u8, thinking.signature, " \t\r\n"));
        },
        .compaction => |comp| {
            const raw = std.mem.trim(u8, comp.signature, " \t\r\n");
            if (raw.len > 0 and raw[0] == '{' and producer.compatible_for(target)) {
                try separator(w, count);
                try w.writeAll(raw);
                return;
            }
            if (comp.content.len == 0) return;
            try separator(w, count);
            try w.writeAll(
                "{\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":",
            );
            try codec.write_string(w, comp.content);
            try w.writeAll("}]}");
        },
        .redacted_thinking, .tool_removal => {},
        .tool_addition => |tool| {
            if (!mid_system or tool_removed_later(all_messages, msg_idx, tool.name)) return;
            try separator(w, count);
            try w.writeAll(
                "{\"type\":\"additional_tools\",\"role\":\"developer\"," ++
                    "\"tools\":[{\"type\":\"function\",\"name\":",
            );
            try codec.write_string(w, tool.name);
            try w.writeAll(",\"description\":");
            try codec.write_string(w, tool.description);
            try w.writeAll(",\"parameters\":");
            try w.writeAll(tool.schema);
            try w.writeAll(",\"strict\":false}]}");
        },
        .tool_call => |call| {
            if (role != .assistant) return;
            try separator(w, count);
            try w.writeAll("{\"type\":\"function_call\",\"call_id\":");
            try codec.write_string(w, call.id);
            try w.writeAll(",\"name\":");
            try codec.write_string(w, call.name);
            try w.writeAll(",\"arguments\":");
            try codec.write_string(w, if (call.args_json.len > 0) call.args_json else "{}");
            try w.writeByte('}');
        },
        .text => |text| {
            try separator(w, count);
            if (mid_system) {
                try w.writeAll(
                    "{\"role\":\"developer\",\"content\":[{\"type\":\"input_text\",\"text\":",
                );
            } else if (role == .assistant) {
                try w.writeAll(
                    "{\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":",
                );
            } else try w.writeAll(
                "{\"role\":\"user\",\"content\":[{\"type\":\"input_text\",\"text\":",
            );
            try codec.write_string(w, text);
            try w.writeAll("}]}");
        },
        .image => |image| {
            if (role != .user or mid_system) return;
            try separator(w, count);
            try w.writeAll(
                "{\"role\":\"user\",\"content\":[{\"type\":\"input_image\",\"image_url\":",
            );
            try write_data_url(w, image);
            try w.writeAll("}]}");
        },
        .tool_result => |result| {
            if (role != .user or mid_system) return;
            try separator(w, count);
            try write_result(w, result);
        },
    }
}

fn write_result(w: *Writer, result: types.ToolResult) Writer.Error!void {
    try w.writeAll("{\"type\":\"function_call_output\",\"call_id\":");
    try codec.write_string(w, result.call_id);
    var has_image = false;
    var text_length: usize = 0;
    for (result.parts) |part| {
        switch (part) {
            .image => has_image = true,
            .text => |text| text_length += text.len,
        }
    }
    try w.writeAll(",\"output\":");
    if (!has_image) {
        try w.writeByte('"');
        for (result.parts) |part| {
            assert(part == .text);
            try codec.write_string_inner(w, part.text);
        }
        try w.writeAll("\"}");
        return;
    }
    // Images ride in the output as input_text and input_image items.
    try w.writeAll("[{\"type\":\"input_text\",\"text\":\"");
    for (result.parts) |part| {
        switch (part) {
            .text => |text| try codec.write_string_inner(w, text),
            .image => {},
        }
    }
    if (text_length == 0) try w.writeAll("(no output)");
    try w.writeAll("\"}");
    var img_index: usize = 0;
    for (result.parts) |part| {
        switch (part) {
            .image => |image| {
                img_index += 1;
                if (image.label.len > 0) {
                    try w.writeAll(",{\"type\":\"input_text\",\"text\":\"[");
                    try w.print("{d}] ", .{img_index});
                    try codec.write_string_inner(w, image.label);
                    try w.writeAll("\"}");
                }
                try w.writeAll(",{\"type\":\"input_image\",\"image_url\":");
                try write_data_url(w, image);
                try w.writeByte('}');
            },
            .text => {},
        }
    }
    try w.writeAll("]}");
}

// Stream events

/// The event types that the stream reads; the others are skipped.
const EventKind = enum {
    @"response.output_text.delta",
    @"response.reasoning_text.delta",
    @"response.reasoning_summary_text.delta",
    @"response.reasoning_summary_part.added",
    @"response.output_item.added",
    @"response.function_call_arguments.delta",
    @"response.function_call_arguments.done",
    @"response.output_item.done",
    @"response.completed",
    @"response.incomplete",
    @"response.failed",
    @"error",
};

/// The output item types that the stream reads.
const ItemKind = enum { reasoning, function_call, compaction };
const IncompleteReason = enum { max_output_tokens, content_filter };

/// One SSE frame's data into events. A stream needs a terminal event.
pub fn parse(state: *stream.State, frame: []const u8) stream.Error!void {
    const doc = (try state.parse(frame)) orelse return;
    const root: Document.Index = .root;
    if (doc.tag(root) != .object) return;
    const kind = std.meta.stringToEnum(
        EventKind,
        stream.string(&doc, stream.get(&doc, root, "type")),
    ) orelse return;
    switch (kind) {
        .@"response.output_text.delta" => {
            try state.emit(.{ .text_delta = stream.string(&doc, stream.get(&doc, root, "delta")) });
        },
        .@"response.reasoning_text.delta" => {
            try state.emit(
                .{ .thinking_delta = stream.string(&doc, stream.get(&doc, root, "delta")) },
            );
        },
        .@"response.reasoning_summary_text.delta" => {
            const delta = stream.string(&doc, stream.get(&doc, root, "delta"));
            if (delta.len == 0) return;
            const output = stream.integer(&doc, stream.get(&doc, root, "output_index")) orelse 0;
            const summary = stream.integer(&doc, stream.get(&doc, root, "summary_index")) orelse 0;
            // Summary parts join with one blank line.
            const boundary = state.summary_pending or output != state.summary_output or
                summary != state.summary_index;
            if (state.has_summary and boundary) try state.emit(.{ .thinking_delta = "\n\n" });
            try state.emit(.{ .thinking_delta = delta });
            state.has_summary = true;
            state.summary_pending = false;
            state.summary_output = output;
            state.summary_index = summary;
        },
        .@"response.reasoning_summary_part.added" => state.summary_pending = true,
        .@"response.output_item.added" => {
            const item = stream.get(&doc, root, "item");
            const item_kind = std.meta.stringToEnum(
                ItemKind,
                stream.string(&doc, stream.get(&doc, item, "type")),
            ) orelse return;
            switch (item_kind) {
                .reasoning => {
                    state.summary_pending = true;
                    try state.emit(.thinking_start);
                },
                .function_call => try tool_item(state, &doc, item, false),
                .compaction => {},
            }
        },
        .@"response.function_call_arguments.delta" => {
            const index = stream.small_index(
                &doc,
                stream.get(&doc, root, "output_index"),
            ) orelse return;
            try state.tool_args(index, stream.string(&doc, stream.get(&doc, root, "delta")));
        },
        .@"response.function_call_arguments.done" => {
            const index = stream.small_index(
                &doc,
                stream.get(&doc, root, "output_index"),
            ) orelse return;
            const arguments = stream.get(&doc, root, "arguments");
            if (stream.is_string(&doc, arguments))
                try state.tool_end(index, stream.string(&doc, arguments));
        },
        .@"response.output_item.done" => {
            const item = stream.get(&doc, root, "item");
            const item_kind = std.meta.stringToEnum(
                ItemKind,
                stream.string(&doc, stream.get(&doc, item, "type")),
            ) orelse return;
            switch (item_kind) {
                .function_call => try tool_item(state, &doc, item, true),
                .reasoning => if (stream.string(
                    &doc,
                    stream.get(&doc, item, "encrypted_content"),
                ).len > 0) {
                    // The item as its bytes came: it goes back byte for byte.
                    var list: [32]members.Member = undefined;
                    const found = members.members(frame, &list) catch return;
                    const raw = members.find(found, "item") orelse return;
                    try state.emit(.{ .signature = try state.arena().dupe(u8, raw.value) });
                },
                .compaction => {
                    var list: [32]members.Member = undefined;
                    const found = members.members(frame, &list) catch return;
                    const raw = members.find(found, "item") orelse return;
                    try state.emit(.{ .compaction_item = try state.arena().dupe(u8, raw.value) });
                },
            }
        },
        .@"response.completed", .@"response.incomplete" => {
            const response = stream.get(&doc, root, "response");
            const status = stream.string(&doc, stream.get(&doc, response, "status"));
            if (std.meta.stringToEnum(enum { failed, cancelled }, status)) |bad_status| {
                const failure = stream.get(&doc, response, "error");
                const message = stream.string(&doc, stream.get(&doc, failure, "message"));
                const code = stream.string(&doc, stream.get(&doc, failure, "code"));
                const class: types.FailClass = if (bad_status == .failed and
                    !recover.is_request_too_large(0, code) and
                    !recover.is_request_too_large(0, message) and
                    (recover.is_transient_text(code) or recover.is_transient_text(message)))
                    .transient
                else
                    .permanent;
                return state.fail(class, if (message.len > 0)
                    message
                else
                    "the response did not complete");
            }
            state.usage = usage_of(&doc, stream.get(&doc, response, "usage"));
            try state.emit(.{ .usage = state.usage });
            if (kind == .@"response.incomplete") {
                const details = stream.get(&doc, response, "incomplete_details");
                const text = stream.string(&doc, stream.get(&doc, details, "reason"));
                const reason = std.meta.stringToEnum(IncompleteReason, text);
                const label = if (reason) |known| switch (known) {
                    .max_output_tokens => {
                        try state.tool_end_all();
                        return state.emit(.{ .stop = .length });
                    },
                    .content_filter => @tagName(known),
                } else text;
                return state.fail(.permanent, try state.print(
                    "the response is incomplete: {s}",
                    .{label},
                ));
            }
            try state.tool_end_all();
            try state.emit(.{ .stop = if (state.has_tools()) .tool_use else .end_turn });
        },
        .@"response.failed", .@"error" => {
            var failure = stream.get(&doc, root, "error");
            if (failure == null)
                failure = stream.get(&doc, stream.get(&doc, root, "response"), "error");
            const message = stream.string(&doc, stream.get(&doc, failure, "message"));
            const code = stream.string(&doc, stream.get(&doc, failure, "code"));
            const retryable = !recover.is_request_too_large(0, code) and
                !recover.is_request_too_large(0, message) and
                (recover.is_transient_text(code) or recover.is_transient_text(message));
            try state.fail(if (retryable)
                .transient
            else
                .permanent, if (message.len > 0) message else "the response failed");
        },
    }
}

/// A function item carries the call's identity; the arguments alone do not.
fn tool_item(
    state: *stream.State,
    doc: *const Document,
    item: ?Document.Index,
    final: bool,
) stream.Error!void {
    const index = stream.small_index(doc, stream.get(doc, .root, "output_index")) orelse return;
    const id = stream.string(doc, stream.get(doc, item, "call_id"));
    const name = stream.string(doc, stream.get(doc, item, "name"));
    if (id.len == 0 or name.len == 0) return;
    // The done item of a call that the stream already opened only ends it.
    if (final and state.has_tool(index)) {
        const arguments = stream.get(doc, item, "arguments");
        return state.tool_end(index, if (stream.is_string(doc, arguments))
            stream.string(doc, arguments)
        else
            null);
    }
    try state.tool_start(index, id, name);
    const arguments = stream.get(doc, item, "arguments");
    if (!stream.is_string(doc, arguments)) return;
    if (final) return state.tool_end(index, stream.string(doc, arguments));
    try state.tool_args(index, stream.string(doc, arguments));
}

/// `response.completed` usage: `input_tokens` includes the cached part, so it is subtracted.
pub fn usage_of(doc: *const Document, usage: ?Document.Index) types.Usage {
    var out: types.Usage = .{};
    const cached = stream.get(doc, stream.get(doc, usage, "input_tokens_details"), "cached_tokens");
    out.cache_read = stream.count(doc, cached);
    out.reported.cache_read = stream.integer(doc, cached) != null;
    const input = stream.count(doc, stream.get(doc, usage, "input_tokens"));
    out.input = input -| out.cache_read;
    out.reported.input = stream.integer(doc, stream.get(doc, usage, "input_tokens")) != null and
        out.reported.cache_read and input >= out.cache_read;
    out.output = stream.count(doc, stream.get(doc, usage, "output_tokens"));
    out.reported.output = stream.integer(doc, stream.get(doc, usage, "output_tokens")) != null;
    out.cost = stream.number(doc, stream.get(doc, usage, "cost"));
    assert(out.input <= input);
    if (out.reported.input) assert(out.cache_read <= input);
    return out;
}

const testing = std.testing;

test "providers responses: failed and error events classify transient markers accurately" {
    var state: stream.State = .init(testing.allocator);
    defer state.deinit();

    try state.begin();
    try parse(
        &state,
        "{\"type\":\"response.failed\",\"response\":{\"error\":" ++
            "{\"code\":\"MALFORMED_RESPONSE\",\"message\":\"bad upstream SSE\"}}}",
    );
    try testing.expectEqual(@as(usize, 1), state.events.items.len);
    try testing.expectEqual(types.FailClass.transient, state.events.items[0].@"error".class);

    var state2: stream.State = .init(testing.allocator);
    defer state2.deinit();
    try state2.begin();
    try parse(
        &state2,
        "{\"type\":\"response.completed\",\"response\":{\"status\":\"failed\"," ++
            "\"error\":{\"code\":\"throttled\"," ++
            "\"message\":\"Too many tokens, please slow down\"}}}",
    );
    try testing.expectEqual(@as(usize, 1), state2.events.items.len);
    try testing.expectEqual(types.FailClass.transient, state2.events.items[0].@"error".class);
}

test "providers responses: gpt-6.3-astra supports low-xhigh and clamps off, none, and minimal" {
    try testing.expect(model_on_wire("gpt-6.3-astra"));
    try testing.expect(model_on_wire("gpt-6-3-astra"));
    try testing.expect(model_on_wire("openai/gpt-6.3-astra"));

    const caps = reasoning_caps("gpt-6.3-astra");
    try testing.expect(!caps.allows_off);
    try testing.expectEqual(types.Effort.low, caps.lowest_effort);
    try testing.expectEqual(types.Effort.medium, caps.default_effort);
    try testing.expectEqual(types.Effort.xhigh, caps.highest_effort);
    for ([_]types.Effort{ .low, .medium, .high, .xhigh }) |level| {
        try testing.expect(caps.efforts.contains(level));
        try testing.expectEqual(
            ReasoningWire{ .effort = level },
            resolve_reasoning("gpt-6.3-astra", .adaptive, level),
        );
    }

    // Reasoning-required family: `off`, `none`, and `minimal` clamp to `low`.
    try testing.expectEqual(
        ReasoningWire{ .effort = .low },
        resolve_reasoning("gpt-6.3-astra", .off, null),
    );
    try testing.expectEqual(
        ReasoningWire{ .effort = .low },
        resolve_reasoning("gpt-6.3-astra", .off, .high),
    );
    try testing.expectEqual(
        ReasoningWire.summary_auto,
        resolve_reasoning("gpt-6.3-astra", .adaptive, null),
    );
    try testing.expectEqual(
        @as(?types.Effort, .low),
        try parse_effort_input("gpt-6.3-astra", "none"),
    );
    try testing.expectEqual(
        @as(?types.Effort, .low),
        try parse_effort_input("gpt-6.3-astra", "minimal"),
    );
    try testing.expectEqual(
        @as(?types.Effort, .low),
        try parse_effort_input("gpt-6.3-astra", "off"),
    );
    try testing.expectEqual(
        @as(?types.Effort, .xhigh),
        try parse_effort_input("gpt-6.3-astra", "xhigh"),
    );
    try testing.expectEqual(
        @as(?types.Effort, .xhigh),
        try parse_effort_input("gpt-6.3-astra", "max"),
    );
    try testing.expectError(error.InvalidEffort, parse_effort_input("gpt-6.3-astra", "turbo"));

    // Optional-reasoning model keeps `.omit` on `.off` and `null` on `none`.
    try testing.expectEqual(ReasoningWire.omit, resolve_reasoning("gpt-5.1-codex", .off, .high));
    try testing.expectEqual(
        @as(?types.Effort, null),
        try parse_effort_input("gpt-5.1-codex", "none"),
    );

    // Body output for gpt-6.3-astra with `.off` emits `low`, never `none` or `minimal`.
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const request: Request = .{ .model = "gpt-6.3-astra", .thinking = .off };
    try build_body(&out.writer, scratch.allocator(), &request, &descriptor_mod.test_chatgpt_direct);
    const low_reasoning = "\"reasoning\":{\"effort\":\"low\",\"summary\":\"auto\"}";
    try testing.expect(std.mem.find(u8, out.written(), low_reasoning) != null);
}

test "providers responses: check_response_model normalizes dots and hyphens" {
    var doc = try Document.parse(
        testing.allocator,
        "{\"type\":\"response.completed\"," ++
            "\"response\":{\"id\":\"r1\",\"model\":\"gpt-6-3-astra\"}}",
    );
    defer doc.deinit(testing.allocator);
    const cmp = check_response_model("gpt-6.3-astra", &doc);
    try testing.expect(cmp == .canonical);
    try testing.expect(cmp.matched());
    try testing.expect(!cmp.is_mismatch());

    const miss = check_response_model("gpt-6.2-astra", &doc);
    try testing.expect(miss == .mismatch);
    try testing.expect(miss.is_mismatch());
}
