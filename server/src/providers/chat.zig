//! The OpenAI Chat Completions wire, used by OpenAI, OpenRouter, DeepSeek, Groq, local servers
//! and, with the GLM quirks, by Z.ai.

const std = @import("std");
const assert = std.debug.assert;
const types = @import("types.zig");
const stream = @import("stream.zig");
const descriptor_mod = @import("descriptor.zig");
const recover = @import("recover.zig");
const codec = @import("../wire/codec.zig");
const Document = @import("../wire/document.zig");

const Request = types.Request;
const Descriptor = descriptor_mod.Descriptor;
const Writer = std.Io.Writer;

/// The default output limit: a reserve the provider holds against the credit.
pub const OUTPUT_DEFAULT: u32 = 8_192;
/// GLM's thinking counts against the output limit: 8,192 cut turns that wrote a file.
pub const OUTPUT_GLM_THINKING: u32 = 65_536;
pub const IMAGE_OMITTED = "[image omitted: model takes no images]";
/// The most tool results with images waiting for their user message.
pub const PENDING_MAX: u32 = 4096;

pub const BuildError = Writer.Error || std.mem.Allocator.Error || error{TooManyImages};

/// Classification of an OpenAI Chat Completions endpoint for wire quirks.
pub const EndpointKind = enum {
    /// Standard remote OpenAI-compatible API endpoint.
    remote,
    /// Z.ai GLM endpoint with `thinking` and `tool_stream` quirks.
    glm,
    /// Local llama.cpp-compatible endpoint (loopback/local host, `auth == .none`, or llama id).
    llama_local,
};

/// Effort labels advertised by a server's `chat_template_caps.reasoning_effort_levels`.
pub const TemplateEffort = enum {
    none,
    off,
    minimal,
    low,
    medium,
    high,
    xhigh,
    max,

    pub fn to_effort(level: TemplateEffort) ?types.Effort {
        return switch (level) {
            .none, .off => null,
            .minimal, .low => .low,
            .medium => .medium,
            .high => .high,
            .xhigh, .max => .xhigh,
        };
    }

    pub fn disables_thinking(level: TemplateEffort) bool {
        return switch (level) {
            .none, .off => true,
            .minimal, .low, .medium, .high, .xhigh, .max => false,
        };
    }
};

pub const TemplateEffortSet = std.EnumSet(TemplateEffort);

/// Parsed `chat_template_caps.reasoning_effort_levels` from server metadata or `/models`.
pub const ReasoningEffortCaps = struct {
    /// True when `chat_template_caps.reasoning_effort_levels` was present as a JSON array.
    present: bool = false,
    /// Recognized raw labels from `reasoning_effort_levels`.
    raw_levels: TemplateEffortSet = .empty,
    /// Normalized `types.Effort` levels supported (`low`, `medium`, `high`, `xhigh`).
    efforts: types.EffortSet = .empty,
    /// True when the template explicitly advertises `none` or `off`.
    allows_off: bool = false,
    /// Count of unrecognized strings skipped from `reasoning_effort_levels`.
    unknown_count: u32 = 0,

    pub fn supports_effort(caps: ReasoningEffortCaps, effort: types.Effort) bool {
        return caps.efforts.contains(effort);
    }

    pub fn has_reasoning(caps: ReasoningEffortCaps) bool {
        return caps.efforts.count() > 0;
    }
};

/// Result of parsing server metadata or `/models` JSON for `reasoning_effort_levels`.
pub const MetadataParseResult = union(enum) {
    /// Valid JSON, but no matching `chat_template_caps.reasoning_effort_levels` was found.
    absent,
    /// Found and parsed `chat_template_caps.reasoning_effort_levels`.
    found: ReasoningEffortCaps,
    /// Body was not valid JSON or its root was not an object.
    invalid_json,
};

fn is_loopback_ipv4(host: []const u8) bool {
    if (!std.mem.startsWith(u8, host, "127.")) return false;
    var parts = std.mem.splitScalar(u8, host, '.');
    var count: u8 = 0;
    while (parts.next()) |part| {
        if (part.len == 0 or part.len > 3) return false;
        _ = std.fmt.parseInt(u8, part, 10) catch return false;
        count += 1;
    }
    return count == 4;
}

fn host_of_url(base_url: []const u8) ?[]const u8 {
    const scheme = std.mem.find(u8, base_url, "://") orelse return null;
    const after_scheme = base_url[scheme + 3 ..];
    const authority_end = std.mem.findAny(u8, after_scheme, "/?#") orelse after_scheme.len;
    var authority = after_scheme[0..authority_end];
    if (std.mem.findLast(u8, authority, "@")) |at| authority = authority[at + 1 ..];
    if (authority.len == 0) return null;
    if (authority[0] == '[') {
        const close = std.mem.findScalar(u8, authority[1..], ']') orelse return null;
        return authority[1 .. 1 + close];
    }
    const colon = std.mem.findScalar(u8, authority, ':') orelse authority.len;
    return if (colon > 0) authority[0..colon] else null;
}

const LocalHost = enum {
    localhost,
    @"::1",
    @"0.0.0.0",
};

fn is_local_url(base_url: []const u8) bool {
    const host = host_of_url(base_url) orelse return false;
    var lower_buf: [16]u8 = undefined;
    if (host.len <= lower_buf.len) {
        const lower = lower_buf[0..host.len];
        std.ascii.lowerString(lower, host);
        if (std.meta.stringToEnum(LocalHost, lower) != null) return true;
    }
    if (is_loopback_ipv4(host)) return true;
    return std.ascii.endsWithIgnoreCase(host, ".localhost") or
        std.ascii.endsWithIgnoreCase(host, ".local");
}

fn has_llama_id(id: []const u8) bool {
    var lower_buf: [64]u8 = undefined;
    const take = @min(id.len, lower_buf.len);
    const lower = lower_buf[0..take];
    std.ascii.lowerString(lower, id[0..take]);
    return std.mem.find(u8, lower, "llama") != null;
}

/// Classifies `descriptor` on the Chat Completions wire.
pub fn endpoint_kind(descriptor: *const Descriptor) EndpointKind {
    if (descriptor.quirks.glm) return .glm;
    if (descriptor.auth == .none or has_llama_id(descriptor.id) or
        is_local_url(descriptor.base_url))
    {
        return .llama_local;
    }
    return .remote;
}

fn parse_template_effort(raw: []const u8) ?TemplateEffort {
    var lower_buf: [16]u8 = undefined;
    if (raw.len == 0 or raw.len > lower_buf.len) return null;
    const lower = lower_buf[0..raw.len];
    std.ascii.lowerString(lower, raw);
    return std.meta.stringToEnum(TemplateEffort, lower);
}

/// Parses `chat_template_caps.reasoning_effort_levels` from an object container (`/props` or a
/// `/models` entry), checking both direct `chat_template_caps` and `meta.chat_template_caps`.
pub fn parse_template_caps(doc: *const Document, container: Document.Index) ?ReasoningEffortCaps {
    const caps_obj = stream.get(doc, container, "chat_template_caps") orelse
        stream.get(doc, stream.get(doc, container, "meta"), "chat_template_caps") orelse
        return null;
    const levels = stream.get(doc, caps_obj, "reasoning_effort_levels") orelse return null;
    if (doc.tag(levels) != .array) return null;
    var out: ReasoningEffortCaps = .{ .present = true };
    for (0..doc.len(levels)) |position| {
        const element = doc.element(levels, @intCast(position));
        if (doc.tag(element) != .string) {
            out.unknown_count += 1;
            continue;
        }
        const raw = doc.string(element);
        if (parse_template_effort(raw)) |level| {
            out.raw_levels.insert(level);
            if (level.to_effort()) |effort| out.efforts.insert(effort);
            if (level.disables_thinking()) out.allows_off = true;
        } else {
            out.unknown_count += 1;
        }
    }
    return out;
}

fn entry_model_id(doc: *const Document, item: Document.Index) []const u8 {
    for ([_][]const u8{ "id", "model", "name", "model_alias" }) |field_name| {
        const value = stream.string(doc, stream.get(doc, item, field_name));
        if (value.len > 0) return value;
    }
    return "";
}

fn find_caps_in_array(
    doc: *const Document,
    array: Document.Index,
    model_id: ?[]const u8,
) ?ReasoningEffortCaps {
    if (doc.tag(array) != .array) return null;
    for (0..doc.len(array)) |position| {
        const item = doc.element(array, @intCast(position));
        if (doc.tag(item) != .object) continue;
        if (model_id) |wanted| {
            const item_id = entry_model_id(doc, item);
            if (item_id.len == 0 or !types.model_ids_match(wanted, item_id)) continue;
        }
        if (parse_template_caps(doc, item)) |caps| return caps;
    }
    return null;
}

/// Parses optional `chat_template_caps.reasoning_effort_levels` from an OpenAI-compatible or
/// `llama.cpp` server metadata (`/props`) or `/models` JSON response. When `model_id` is given,
/// `/models` entries are matched using canonical model-id comparison.
pub fn parse_reasoning_effort_levels(
    scratch: std.mem.Allocator,
    body: []const u8,
    model_id: ?[]const u8,
) std.mem.Allocator.Error!MetadataParseResult {
    const trimmed = std.mem.trim(u8, body, " \t\r\n");
    var doc = Document.parse(scratch, trimmed) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .invalid_json,
    };
    defer doc.deinit(scratch);
    if (doc.tag(.root) != .object) return .invalid_json;
    if (parse_template_caps(&doc, .root)) |caps| {
        if (model_id) |wanted| {
            const root_id = entry_model_id(&doc, .root);
            if (root_id.len == 0 or types.model_ids_match(wanted, root_id)) {
                return .{ .found = caps };
            }
        } else {
            return .{ .found = caps };
        }
    }
    for ([_][]const u8{ "data", "models" }) |list_field| {
        if (stream.get(&doc, .root, list_field)) |list| {
            if (find_caps_in_array(&doc, list, model_id)) |caps| return .{ .found = caps };
        }
    }
    return .absent;
}

/// Extracts the returned model id from a Chat Completions response or chunk, if present.
pub fn response_model(doc: *const Document) ?[]const u8 {
    if (doc.tag(.root) != .object) return null;
    const model = stream.string(doc, stream.get(doc, .root, "model"));
    return if (model.len > 0) model else null;
}

/// Compares the model id in a Chat Completions payload against `requested` canonically.
pub fn check_response_model(requested: []const u8, doc: *const Document) types.ModelComparison {
    return types.compare_model_id(requested, response_model(doc) orelse "");
}

/// Whether the model takes images on this provider.
pub fn takes_images(descriptor: *const Descriptor, model: []const u8) bool {
    switch (descriptor.quirks.images) {
        .all => return true,
        .none => return false,
        .glm_vision => {
            // `glm-4.5v`, `glm-5v-turbo`: the version digits, then `v`.
            var id = model;
            if (std.ascii.startsWithIgnoreCase(id, "glm-")) id = id[4..];
            var at: usize = 0;
            while (at < id.len and (id[at] == '.' or std.ascii.isDigit(id[at]))) at += 1;
            return at > 0 and at < id.len and std.ascii.toLower(id[at]) == 'v';
        },
    }
}

const Pending = struct { message: u32, block: u32 };

pub fn build_body(
    w: *Writer,
    scratch: std.mem.Allocator,
    request: *const Request,
    descriptor: *const Descriptor,
) BuildError!void {
    const endpoint = endpoint_kind(descriptor);
    const glm = endpoint == .glm;
    try w.writeAll("{\"model\":");
    try codec.write_string(w, request.model);
    try w.writeAll(",\"stream\":true,\"stream_options\":{\"include_usage\":true}");
    const default_output = if (glm and request.thinking != .off)
        OUTPUT_GLM_THINKING
    else
        OUTPUT_DEFAULT;
    const field = if (descriptor.quirks.completion_tokens_field)
        "max_completion_tokens"
    else
        "max_tokens";
    try w.print(",\"{s}\":{d}", .{ field, request.max_output orelse default_output });
    switch (endpoint) {
        .glm => {
            const kind = if (request.thinking == .off) "disabled" else "enabled";
            try w.print(",\"thinking\":{{\"type\":\"{s}\",\"clear_thinking\":false}}", .{kind});
            // Without it GLM sends the tool arguments in one chunk at the end.
            if (request.tools.len > 0) try w.writeAll(",\"tool_stream\":true");
        },
        .remote => if (descriptor.flags.effort_levels and request.thinking == .adaptive) {
            if (request.effort) |effort| try w.print(",\"reasoning_effort\":\"{t}\"", .{effort});
        },
        .llama_local => if (descriptor.flags.effort_levels and request.thinking == .adaptive) {
            if (request.effort) |effort| {
                // Local llama.cpp servers started with `reasoning = off` require
                // `enable_thinking: true` alongside `reasoning_effort` to activate thinking.
                try w.print(
                    ",\"reasoning_effort\":\"{t}\",\"enable_thinking\":true",
                    .{effort},
                );
            }
        },
    }
    if (request.tools.len > 0) {
        try w.writeAll(",\"tools\":[");
        for (request.tools, 0..) |tool, index| {
            if (index > 0) try w.writeByte(',');
            try w.writeAll("{\"type\":\"function\",\"function\":{\"name\":");
            try codec.write_string(w, tool.name);
            try w.writeAll(",\"description\":");
            try codec.write_string(w, tool.description);
            try w.writeAll(",\"parameters\":");
            try w.writeAll(tool.schema);
            try w.writeAll("}}");
        }
        try w.writeByte(']');
    }
    try w.writeAll(",\"messages\":[");
    var count: u32 = 0;
    if (!request.system.is_empty()) {
        try w.writeAll("{\"role\":\"system\",\"content\":\"");
        try codec.write_string_inner(w, request.system.head);
        try codec.write_string_inner(w, request.system.tail);
        try w.writeAll("\"}");
        count += 1;
    }
    const images = takes_images(descriptor, request.model);
    const target = types.Producer.from_parts(descriptor.id, request.model);
    var pending: std.ArrayList(Pending) = .empty;
    defer pending.deinit(scratch);
    for (request.messages, 0..) |message, message_index| {
        switch (message.role) {
            .assistant => {
                try flush_images(w, &count, request, &pending);
                try separator(w, &count);
                try write_assistant(w, message, glm, target);
            },
            .user => {
                var other = false;
                for (message.blocks, 0..) |block, block_index| {
                    const result = switch (block) {
                        .tool_result => |result| result,
                        else => {
                            other = true;
                            continue;
                        },
                    };
                    try separator(w, &count);
                    const has_image = result_has_image(result);
                    if (has_image and images) {
                        if (pending.items.len >= PENDING_MAX) return error.TooManyImages;
                        try pending.append(
                            scratch,
                            .{ .message = @intCast(message_index), .block = @intCast(block_index) },
                        );
                    }
                    try write_tool_message(w, result, has_image and !images);
                }
                const only_results = message.blocks.len > 0 and !other;
                const empty_mid_sys = message.mid_system and !has_chat_user_content(message);
                if (!only_results and !empty_mid_sys) {
                    try flush_images(w, &count, request, &pending);
                    try separator(w, &count);
                    try write_user(w, message, images);
                }
            },
        }
    }
    try flush_images(w, &count, request, &pending);
    try w.writeAll("]}");
}

fn separator(w: *Writer, count: *u32) Writer.Error!void {
    if (count.* > 0) try w.writeByte(',');
    count.* += 1;
}

fn result_has_image(result: types.ToolResult) bool {
    for (result.parts) |part| {
        if (part == .image) return true;
    }
    return false;
}

fn write_data_url(w: *Writer, image: types.Image) Writer.Error!void {
    try w.writeAll("\"data:");
    try codec.write_string_inner(w, image.media_type);
    try w.writeAll(";base64,");
    try codec.write_string_inner(w, image.data);
    try w.writeByte('"');
}

fn write_image_part(w: *Writer, image: types.Image) Writer.Error!void {
    try w.writeAll("{\"type\":\"image_url\",\"image_url\":{\"url\":");
    try write_data_url(w, image);
    try w.writeAll("}}");
}

fn has_chat_user_content(message: types.Message) bool {
    for (message.blocks) |block| {
        switch (block.wire_text()) {
            .text => |t| if (t.len > 0) return true,
            .image => return true,
            else => {},
        }
    }
    return false;
}

fn write_user(w: *Writer, message: types.Message, images: bool) Writer.Error!void {
    const role_str: []const u8 = if (message.mid_system) "system" else "user";
    var has_image = false;
    for (message.blocks) |block| {
        if (block == .image) has_image = true;
    }
    if (!has_image or !images) {
        try w.print("{{\"role\":\"{s}\",\"content\":\"", .{role_str});
        for (message.blocks) |block| {
            switch (block.wire_text()) {
                .text => |text| try codec.write_string_inner(w, text),
                else => {},
            }
        }
        if (has_image) try codec.write_string_inner(w, IMAGE_OMITTED);
        try w.writeAll("\"}");
        return;
    }
    try w.print("{{\"role\":\"{s}\",\"content\":[", .{role_str});
    var parts: u32 = 0;
    for (message.blocks) |block| {
        switch (block.wire_text()) {
            .text => |text| {
                if (parts > 0) try w.writeByte(',');
                try w.writeAll("{\"type\":\"text\",\"text\":");
                try codec.write_string(w, text);
                try w.writeByte('}');
                parts += 1;
            },
            .image => |image| {
                if (parts > 0) try w.writeByte(',');
                try write_image_part(w, image);
                parts += 1;
            },
            else => {},
        }
    }
    try w.writeAll("]}");
}

fn write_assistant(
    w: *Writer,
    message: types.Message,
    glm: bool,
    target: types.Producer,
) Writer.Error!void {
    try w.writeAll("{\"role\":\"assistant\",\"content\":\"");
    for (message.blocks) |block| {
        switch (block) {
            .text => |text| try codec.write_string_inner(w, text),
            .compaction => |comp| if (comp.content.len > 0) {
                try codec.write_string_inner(w, comp.content);
            },
            else => {},
        }
    }
    try w.writeByte('"');
    if (glm and message.producer.compatible_for(target)) {
        // GLM is the only chat provider that takes its own thinking back.
        var has_thinking = false;
        for (message.blocks) |block| {
            switch (block) {
                .thinking => |thinking| {
                    if (thinking.text.len == 0) continue;
                    if (!has_thinking) try w.writeAll(",\"reasoning_content\":\"");
                    has_thinking = true;
                    try codec.write_string_inner(w, thinking.text);
                },
                else => {},
            }
        }
        if (has_thinking) try w.writeByte('"');
    }
    var calls: u32 = 0;
    for (message.blocks) |block| {
        const call = switch (block) {
            .tool_call => |call| call,
            else => continue,
        };
        try w.writeAll(if (calls == 0) ",\"tool_calls\":[" else ",");
        try w.writeAll("{\"id\":");
        try codec.write_string(w, call.id);
        try w.writeAll(",\"type\":\"function\",\"function\":{\"name\":");
        try codec.write_string(w, call.name);
        try w.writeAll(",\"arguments\":");
        try codec.write_string(w, if (call.args_json.len > 0) call.args_json else "{}");
        try w.writeAll("}}");
        calls += 1;
    }
    assert(calls <= message.blocks.len);
    if (calls > 0) try w.writeByte(']');
    try w.writeByte('}');
}

/// A tool message carries text only.
fn write_tool_message(w: *Writer, result: types.ToolResult, image_omitted: bool) Writer.Error!void {
    try w.writeAll("{\"role\":\"tool\",\"tool_call_id\":");
    try codec.write_string(w, result.call_id);
    try w.writeAll(",\"content\":\"");
    var length: usize = 0;
    for (result.parts) |part| {
        switch (part) {
            .text => |text| {
                try codec.write_string_inner(w, text);
                length += text.len;
            },
            .image => {},
        }
    }
    if (image_omitted) {
        if (length > 0) try w.writeAll("\\n");
        try codec.write_string_inner(w, IMAGE_OMITTED);
        length += IMAGE_OMITTED.len;
    }
    if (length == 0) try w.writeAll("(no output)");
    try w.writeAll("\"}");
}

/// The images of the tool results just written, in one user message after them: each call's
/// images behind a text part that names its id.
fn flush_images(
    w: *Writer,
    count: *u32,
    request: *const Request,
    pending: *std.ArrayList(Pending),
) Writer.Error!void {
    if (pending.items.len == 0) return;
    try separator(w, count);
    try w.writeAll("{\"role\":\"user\",\"content\":[");
    for (pending.items, 0..) |item, index| {
        if (index > 0) try w.writeByte(',');
        assert(item.message < request.messages.len);
        const blocks = request.messages[item.message].blocks;
        assert(item.block < blocks.len);
        assert(blocks[item.block] == .tool_result);
        const result = blocks[item.block].tool_result;
        try w.writeAll("{\"type\":\"text\",\"text\":\"Image output of tool call ");
        try codec.write_string_inner(w, result.call_id);
        try w.writeAll(":\"}");
        var img_index: usize = 0;
        for (result.parts) |part| {
            switch (part) {
                .image => |image| {
                    img_index += 1;
                    if (image.label.len > 0) {
                        try w.writeAll(",{\"type\":\"text\",\"text\":\"[");
                        try w.print("{d}] ", .{img_index});
                        try codec.write_string_inner(w, image.label);
                        try w.writeAll("\"}");
                    }
                    try w.writeByte(',');
                    try write_image_part(w, image);
                },
                .text => {},
            }
        }
    }
    try w.writeAll("]}");
    pending.clearRetainingCapacity();
}

// Stream events

/// The finish reasons that the stream reads; another reason ends the turn.
const FinishReason = enum { tool_calls, function_call, length, content_filter, @"error" };

fn stop_of(reason: ?FinishReason) types.StopReason {
    const known = reason orelse return .end_turn;
    return switch (known) {
        .tool_calls, .function_call => .tool_use,
        .length => .length,
        .content_filter, .@"error" => .end_turn,
    };
}

/// One SSE frame's data into events. `[DONE]` ends the stream.
pub fn parse(state: *stream.State, frame: []const u8) stream.Error!void {
    if (std.mem.eql(u8, std.mem.trim(u8, frame, " "), "[DONE]")) return finish_stop(state);
    const doc = (try state.parse(frame)) orelse return;
    const root: Document.Index = .root;
    if (doc.tag(root) != .object) return;
    if (stream.get(&doc, root, "error")) |failure| {
        var message = stream.string(&doc, stream.get(&doc, failure, "message"));
        if (message.len == 0) message = stream.string(&doc, failure);
        if (message.len == 0) message = "the provider sent an error";
        return state.fail(class_of_event(&doc, failure), message);
    }
    if (stream.get(&doc, root, "choices")) |choices| {
        if (doc.tag(choices) == .array) {
            for (0..doc.len(choices)) |position| {
                try choice(state, &doc, doc.element(choices, @intCast(position)));
            }
        }
    }
    if (stream.get(&doc, root, "usage")) |usage| {
        if (doc.tag(usage) == .object) {
            state.usage = usage_of(&doc, usage);
            try state.emit(.{ .usage = state.usage });
        }
    }
}

fn choice(state: *stream.State, doc: *const Document, at: Document.Index) stream.Error!void {
    const delta = stream.get(doc, at, "delta");
    const reasoning = stream.string(doc, stream.get(doc, delta, "reasoning_content"));
    if (reasoning.len > 0) try state.emit(.{ .thinking_delta = reasoning });
    const reasoning_router = stream.string(doc, stream.get(doc, delta, "reasoning"));
    if (reasoning_router.len > 0) try state.emit(.{ .thinking_delta = reasoning_router });
    const content = stream.string(doc, stream.get(doc, delta, "content"));
    if (content.len > 0) try state.emit(.{ .text_delta = content });
    if (stream.get(doc, delta, "tool_calls")) |calls| {
        if (doc.tag(calls) == .array) {
            for (0..doc.len(calls)) |position| {
                const call = doc.element(calls, @intCast(position));
                const index = stream.small_index(
                    doc,
                    stream.get(doc, call, "index"),
                ) orelse continue;
                const function = stream.get(doc, call, "function");
                const id = stream.string(doc, stream.get(doc, call, "id"));
                if (id.len > 0) try state.tool_start(
                    index,
                    id,
                    stream.string(doc, stream.get(doc, function, "name")),
                );
                try state.tool_args(
                    index,
                    stream.string(doc, stream.get(doc, function, "arguments")),
                );
            }
        }
    }
    const reason = stream.string(doc, stream.get(doc, at, "finish_reason"));
    if (reason.len == 0) return;
    const known = std.meta.stringToEnum(FinishReason, reason);
    if (known == .content_filter) {
        return state.fail(
            .permanent,
            "content_filter: the provider stopped the answer (content flagged by its safety " ++
                "filters)",
        );
    }
    if (known == .@"error") {
        return state.fail(
            .transient,
            "finish_reason: error (upstream SSE stream failed mid-response)",
        );
    }
    try state.tool_end_all();
    // The usage chunk comes after the finish reason: the stop waits for it.
    state.pending_stop = stop_of(known);
}

/// `[DONE]` or the end of the bytes: the stop that waited for the usage.
pub fn finish_stop(state: *stream.State) stream.Error!void {
    const reason = state.pending_stop orelse return;
    state.pending_stop = null;
    try state.emit(.{ .stop = reason });
}

fn class_of_event(doc: *const Document, failure: Document.Index) types.FailClass {
    const kind = stream.string(doc, stream.get(doc, failure, "type"));
    const code_text = stream.string(doc, stream.get(doc, failure, "code"));
    var message = stream.string(doc, stream.get(doc, failure, "message"));
    if (message.len == 0) message = stream.string(doc, failure);
    if (recover.is_request_too_large(0, kind) or
        recover.is_request_too_large(0, code_text) or
        recover.is_request_too_large(0, message)) return .permanent;
    if (stream.integer(doc, stream.get(doc, failure, "code"))) |code| {
        if (code == 429 or code >= 500) return .transient;
    }
    if (recover.is_transient_text(kind) or
        recover.is_transient_text(code_text) or
        recover.is_transient_text(message)) return .transient;
    return .permanent;
}

/// The usage chunk. The cached tokens come in three dialects: OpenAI
/// (`prompt_tokens_details.cached_tokens`), DeepSeek (`prompt_cache_hit_tokens`) and Moonshot
/// (`cached_tokens`). `input` is `prompt_tokens` without them.
pub fn usage_of(doc: *const Document, usage: Document.Index) types.Usage {
    var out: types.Usage = .{};
    const fields = [_]?Document.Index{
        stream.get(doc, stream.get(doc, usage, "prompt_tokens_details"), "cached_tokens"),
        stream.get(doc, usage, "prompt_cache_hit_tokens"),
        stream.get(doc, usage, "cached_tokens"),
    };
    for (fields) |field| {
        const value = stream.integer(doc, field) orelse continue;
        if (value <= 0 and out.reported.cache_read) continue;
        out.cache_read = if (value > 0) @intCast(value) else 0;
        out.reported.cache_read = true;
        if (value > 0) break;
    }
    const prompt = stream.integer(doc, stream.get(doc, usage, "prompt_tokens"));
    const prompt_count = stream.count(doc, stream.get(doc, usage, "prompt_tokens"));
    out.input = prompt_count -| out.cache_read;
    // Without a reported cache part the uncached input is unknown.
    out.reported.input = prompt != null and out.reported.cache_read and
        prompt_count >= out.cache_read;
    out.output = stream.count(doc, stream.get(doc, usage, "completion_tokens"));
    out.reported.output = stream.integer(doc, stream.get(doc, usage, "completion_tokens")) != null;
    out.cost = stream.number(doc, stream.get(doc, usage, "cost"));
    return out;
}

const testing = std.testing;

test "providers chat: mid-stream finish_reason error and transient SSE errors classify transient" {
    var state: stream.State = .init(testing.allocator);
    defer state.deinit();

    try state.begin();
    try parse(&state, "{\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"error\"}]}");
    try testing.expectEqual(@as(usize, 1), state.events.items.len);
    try testing.expectEqual(types.FailClass.transient, state.events.items[0].@"error".class);

    var state2: stream.State = .init(testing.allocator);
    defer state2.deinit();
    try state2.begin();
    try parse(
        &state2,
        "{\"error\":{\"type\":\"upstream_error\"," ++
            "\"message\":\"MALFORMED_RESPONSE from upstream SSE\"}}",
    );
    try testing.expectEqual(@as(usize, 1), state2.events.items.len);
    try testing.expectEqual(types.FailClass.transient, state2.events.items[0].@"error".class);

    var state3: stream.State = .init(testing.allocator);
    defer state3.deinit();
    try state3.begin();
    try parse(
        &state3,
        "{\"error\":{\"type\":\"request_too_large\",\"message\":\"Payload too large\"}}",
    );
    try testing.expectEqual(@as(usize, 1), state3.events.items.len);
    try testing.expectEqual(types.FailClass.permanent, state3.events.items[0].@"error".class);
}

test "providers chat: parse_reasoning_effort_levels handles /props, /models, and canonical ids" {
    const props_json =
        \\{"model_alias":"qwen3-32b","chat_template_caps":{
        \\  "supports_tools":true,
        \\  "reasoning_effort_levels":["none","low","medium","high","turbo"]
        \\}}
    ;
    const props = try parse_reasoning_effort_levels(testing.allocator, props_json, null);
    try testing.expect(props == .found);
    try testing.expect(props.found.present);
    try testing.expect(props.found.allows_off);
    try testing.expect(props.found.has_reasoning());
    try testing.expect(props.found.supports_effort(.low));
    try testing.expect(props.found.supports_effort(.medium));
    try testing.expect(props.found.supports_effort(.high));
    try testing.expect(!props.found.supports_effort(.xhigh));
    try testing.expectEqual(@as(u32, 1), props.found.unknown_count);

    const models_json =
        \\{"object":"list","data":[
        \\  {"id":"plain-model"},
        \\  {"id":"qwen-3.5-32b","meta":{"chat_template_caps":{
        \\    "reasoning_effort_levels":["low","high","xhigh"]
        \\  }}}
        \\]}
    ;
    const by_dash = try parse_reasoning_effort_levels(
        testing.allocator,
        models_json,
        "qwen-3-5-32b",
    );
    try testing.expect(by_dash == .found);
    try testing.expect(!by_dash.found.allows_off);
    try testing.expect(by_dash.found.supports_effort(.low));
    try testing.expect(!by_dash.found.supports_effort(.medium));
    try testing.expect(by_dash.found.supports_effort(.high));
    try testing.expect(by_dash.found.supports_effort(.xhigh));

    const plain = try parse_reasoning_effort_levels(testing.allocator, models_json, "plain-model");
    try testing.expectEqual(MetadataParseResult.absent, plain);

    const bad = try parse_reasoning_effort_levels(testing.allocator, "not-json", null);
    try testing.expectEqual(MetadataParseResult.invalid_json, bad);
}

test "providers chat: llama.cpp local endpoints emit enable_thinking with reasoning_effort" {
    const local_desc: Descriptor = .{
        .id = "llama-local",
        .base_url = "http://127.0.0.1:8080/v1",
        .auth = .none,
        .wire = .chat,
    };
    const lan_llama: Descriptor = .{
        .id = "llama-cpp",
        .base_url = "http://192.168.1.50:8080/v1",
        .auth = .bearer,
        .wire = .chat,
    };
    const spoofed_remote: Descriptor = .{
        .id = "cloud",
        .base_url = "https://localhost.example.com/v1",
        .auth = .bearer,
        .wire = .chat,
    };
    const ipv6_local: Descriptor = .{
        .id = "local-v6",
        .base_url = "http://[::1]:8080/v1",
        .auth = .bearer,
        .wire = .chat,
    };
    try testing.expectEqual(EndpointKind.llama_local, endpoint_kind(&local_desc));
    try testing.expectEqual(EndpointKind.llama_local, endpoint_kind(&lan_llama));
    try testing.expectEqual(EndpointKind.llama_local, endpoint_kind(&ipv6_local));
    try testing.expectEqual(EndpointKind.remote, endpoint_kind(&spoofed_remote));
    try testing.expectEqual(EndpointKind.remote, endpoint_kind(descriptor_mod.find("openai").?));
    try testing.expectEqual(EndpointKind.glm, endpoint_kind(descriptor_mod.find("zai").?));

    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();

    // Thinking enabled with effort on local endpoint emits reasoning_effort and enable_thinking.
    var local_on: std.Io.Writer.Allocating = .init(testing.allocator);
    defer local_on.deinit();
    const req_on: Request = .{ .model = "qwen3-32b", .thinking = .adaptive, .effort = .high };
    try build_body(&local_on.writer, scratch.allocator(), &req_on, &local_desc);
    const local_expected = "\"reasoning_effort\":\"high\",\"enable_thinking\":true";
    try testing.expect(std.mem.find(u8, local_on.written(), local_expected) != null);

    // Thinking off on local endpoint emits neither reasoning_effort nor enable_thinking.
    var local_off: std.Io.Writer.Allocating = .init(testing.allocator);
    defer local_off.deinit();
    const req_off: Request = .{ .model = "qwen3-32b", .thinking = .off, .effort = .high };
    try build_body(&local_off.writer, scratch.allocator(), &req_off, &local_desc);
    try testing.expect(std.mem.find(u8, local_off.written(), "reasoning_effort") == null);
    try testing.expect(std.mem.find(u8, local_off.written(), "enable_thinking") == null);

    // Remote OpenAI endpoint emits reasoning_effort without enable_thinking.
    var remote_on: std.Io.Writer.Allocating = .init(testing.allocator);
    defer remote_on.deinit();
    try build_body(
        &remote_on.writer,
        scratch.allocator(),
        &req_on,
        descriptor_mod.find("openai").?,
    );
    try testing.expect(
        std.mem.find(u8, remote_on.written(), "\"reasoning_effort\":\"high\"") != null,
    );
    try testing.expect(std.mem.find(u8, remote_on.written(), "enable_thinking") == null);
}

test "providers chat: check_response_model normalizes dots and hyphens" {
    var doc = try Document.parse(
        testing.allocator,
        "{\"id\":\"chatcmpl-1\",\"model\":\"claude-opus-5-5\",\"choices\":[]}",
    );
    defer doc.deinit(testing.allocator);
    const cmp = check_response_model("claude-opus-5.5", &doc);
    try testing.expect(cmp == .canonical);
    try testing.expect(cmp.matched());
    try testing.expect(!cmp.is_mismatch());

    const miss = check_response_model("claude-sonnet-5.5", &doc);
    try testing.expect(miss == .mismatch);
    try testing.expect(miss.is_mismatch());
}
