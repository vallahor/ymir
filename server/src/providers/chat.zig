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
    const glm = descriptor.quirks.glm;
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
    if (glm) {
        const kind = if (request.thinking == .off) "disabled" else "enabled";
        try w.print(",\"thinking\":{{\"type\":\"{s}\",\"clear_thinking\":false}}", .{kind});
        // Without it GLM sends the tool arguments in one chunk at the end.
        if (request.tools.len > 0) try w.writeAll(",\"tool_stream\":true");
    } else if (descriptor.flags.effort_levels and request.thinking == .adaptive) {
        if (request.effort) |effort| try w.print(",\"reasoning_effort\":\"{t}\"", .{effort});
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
                if (!only_results) {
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

fn write_user(w: *Writer, message: types.Message, images: bool) Writer.Error!void {
    var has_image = false;
    for (message.blocks) |block| {
        if (block == .image) has_image = true;
    }
    if (!has_image or !images) {
        try w.writeAll("{\"role\":\"user\",\"content\":\"");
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
    try w.writeAll("{\"role\":\"user\",\"content\":[");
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
        for (result.parts) |part| {
            switch (part) {
                .image => |image| {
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
