//! The Anthropic Messages wire: the request body and the stream events.

const std = @import("std");
const assert = std.debug.assert;
const types = @import("types.zig");
const stream = @import("stream.zig");
const codec = @import("../wire/codec.zig");
const Document = @import("../wire/document.zig");
const recover = @import("recover.zig");

const Request = types.Request;
const Block = types.Block;
const Writer = std.Io.Writer;

pub const VERSION = "2023-06-01";
pub const FAST_MODE_BETA = "fast-mode-2026-02-01";
pub const THINKING_UPDATES_BETA = "thinking-display-updates-2026-08-18";
pub const INLINE_TOOLS_BETA = "inline-tools-2026-09-15";
pub const CONTEXT_MANAGEMENT_BETA = "context-management-2025-06-27";
pub const COMPACT_BETA = "compact-2026-09-04";

/// The most tools sent strict: strict tools cut the first byte from a median of 2,524 ms to
/// 899 ms, and the API takes 20 at most.
pub const STRICT_TOOLS_MAX: u32 = 4;
/// The thinking budget of a budget model when no effort is set.
pub const BUDGET_DEFAULT: u32 = 10_000;
pub const OUTPUT_ADAPTIVE: u32 = 64_000;
pub const OUTPUT_BUDGET_MODEL: u32 = 16_384;
/// A budget model's output limit is at least the budget plus this.
pub const OUTPUT_OVER_BUDGET: u32 = 8_192;
/// The most messages, blocks and parts of one request body.
pub const PARTS_MAX: u32 = 1 << 20;

const ADAPTIVE_PREFIXES = [_][]const u8{
    "claude-opus-4-6", "claude-opus-4-7", "claude-opus-4-8",  "claude-sonnet-4-6",
    "claude-opus-5",   "claude-sonnet-5", "claude-haiku-5-5", "claude-fable-5",
};

fn has_prefix_in(model: []const u8, prefixes: []const []const u8) bool {
    for (prefixes) |prefix| {
        if (std.mem.startsWith(u8, model, prefix)) return true;
    }
    return false;
}

/// The model thinks adaptively (else it takes a thinking budget).
pub fn adaptive(model: []const u8) bool {
    return has_prefix_in(model, &ADAPTIVE_PREFIXES);
}

/// The context window in tokens.
pub fn window(model: []const u8) u32 {
    return if (adaptive(model)) 1_000_000 else 200_000;
}

/// The model takes strict tools, `eager_input_streaming` and `thinking.display`.
pub fn current(model: []const u8) bool {
    const older = [_][]const u8{ "claude-sonnet-4-5", "claude-opus-4-5", "claude-haiku-4-5" };
    return adaptive(model) or has_prefix_in(model, &older);
}
/// The model accepts `speed: "fast"` on the Claude API. Opus 5.6 has fast mode only on Google
/// Cloud, so the request leaves it out here.
pub fn supports_fast(model: []const u8) bool {
    if (std.mem.startsWith(u8, model, "claude-opus-5-6")) return false;
    const supported = [_][]const u8{
        "claude-opus-5-5",
        "claude-fable-5-2",
        "claude-mythos-5-2",
        "claude-opus-5",
    };
    return has_prefix_in(model, &supported);
}

/// The model requires the `fast-mode-2026-02-01` beta header alongside `speed: "fast"`.
pub fn fast_needs_beta(model: []const u8) bool {
    return std.mem.startsWith(u8, model, "claude-opus-5") and
        !std.mem.startsWith(u8, model, "claude-opus-5-6") and
        !std.mem.startsWith(u8, model, "claude-opus-5-5");
}

/// The model supports mid-conversation `role: "system"` messages and inline tool changes.
/// Claude Sonnet 5 does not support mid-conversation system messages.
pub fn supports_mid_system(model: []const u8) bool {
    if (std.mem.startsWith(u8, model, "claude-sonnet-5") and
        !std.mem.startsWith(u8, model, "claude-sonnet-5-5"))
    {
        return false;
    }
    const supported = [_][]const u8{
        "claude-fable-5",
        "claude-mythos-5",
        "claude-opus-5-6",
        "claude-opus-5-5",
        "claude-opus-5",
        "claude-opus-4-8",
        "claude-sonnet-5-5",
        "claude-haiku-5-5",
    };
    return has_prefix_in(model, &supported);
}

/// The model supports `inline-tools-2026-09-15` (`tool_addition` / `tool_removal` blocks).
pub fn supports_inline_tools(model: []const u8) bool {
    return supports_mid_system(model);
}

/// Whether `request` carries mid-conversation tool changes that need `inline-tools-2026-09-15`.
pub fn needs_inline_tools_beta(request: *const Request, refused: recover.Features) bool {
    if (refused.contains(.inline_tools) or !supports_inline_tools(request.model)) return false;
    for (request.messages) |message| {
        if (!message.mid_system) continue;
        for (message.blocks) |block| {
            if (block == .tool_addition or block == .tool_removal) return true;
        }
    }
    return false;
}

/// The model supports `context-management-2025-06-27`
/// (`clear_tool_uses_20250919`, `clear_thinking_20251015`).
pub fn supports_context_management(model: []const u8) bool {
    return current(model);
}

/// The model supports on-demand signed compaction (`compact-2026-09-04`).
pub fn supports_compaction(model: []const u8) bool {
    const supported = [_][]const u8{
        "claude-fable-5",
        "claude-mythos-5",
        "claude-mythos-preview",
        "claude-opus-5-6",
        "claude-opus-5-5",
        "claude-opus-5",
        "claude-sonnet-5-5",
        "claude-sonnet-5",
        "claude-haiku-5-5",
        "claude-opus-4-8",
        "claude-opus-4-7",
        "claude-opus-4-6",
        "claude-sonnet-4-6",
    };
    return has_prefix_in(model, &supported);
}

/// True when `request.messages` carries an Anthropic signed compaction block.
pub fn has_compaction_block(request: *const Request) bool {
    for (request.messages) |message| {
        if (message.role != .assistant or message.mid_system) continue;
        for (message.blocks) |block| {
            if (block != .compaction) continue;
            const sig = std.mem.trim(u8, block.compaction.signature, " \t\r\n");
            if (sig.len > 0 and sig[0] != '{') return true;
        }
    }
    return false;
}

/// True when the request needs `compact-2026-09-04`
/// (asking for a summary or carrying a signed block).
pub fn needs_compaction_beta(request: *const Request, refused: recover.Features) bool {
    if (refused.contains(.compaction) or !supports_compaction(request.model)) return false;
    return request.compaction != null or has_compaction_block(request);
}

/// True when the request needs `context-management-2025-06-27` (never combined with `compaction`).
pub fn needs_context_management_beta(request: *const Request, refused: recover.Features) bool {
    if (refused.contains(.context_management) or !supports_context_management(request.model)) {
        return false;
    }
    if (request.compaction != null or has_compaction_block(request)) return false;
    const cm = request.context_management;
    return cm.clear_tool_uses_trigger > 0 or cm.clear_thinking_keep_turns > 0;
}

/// The effort the API uses when a request sends none: high on adaptive models; a budget
/// model's default budget is medium's (`BUDGET_DEFAULT`).
pub fn effort_default(model: []const u8) types.Effort {
    return if (adaptive(model)) .high else .medium;
}

/// The highest effort the model takes: the 4.6 models stop at high.
pub fn effort_highest(model: []const u8) types.Effort {
    const high_only = [_][]const u8{ "claude-opus-4-6", "claude-sonnet-4-6" };
    return if (has_prefix_in(model, &high_only)) .high else .xhigh;
}

fn budget_of(effort: ?types.Effort) u32 {
    const level = effort orelse return BUDGET_DEFAULT;
    return switch (level) {
        .low => 4_096,
        .medium => BUDGET_DEFAULT,
        .high => 24_000,
        .xhigh => 48_000,
    };
}

pub const BuildError = Writer.Error || std.mem.Allocator.Error || error{TooManyParts};

const CACHE_SHORT = ",\"cache_control\":{\"type\":\"ephemeral\"}";
const CACHE_LONG = ",\"cache_control\":{\"type\":\"ephemeral\",\"ttl\":\"1h\"}";

/// One content block of a turn: a block of a message.
const Part = struct {
    message: u32,
    block: u32,
};

const WireRole = enum { user, assistant, system };
const Turn = struct { role: WireRole, first: u32, count: u32 };

/// Whether `block` is sent for `message`. Thinking blocks carry a signature that only the wire
/// that produced them can verify; foreign thinking is omitted so a model switch stays valid.
fn sent(
    message: types.Message,
    target: types.Producer,
    block: Block,
    inline_tools_ok: bool,
    compaction_ok: bool,
) bool {
    return switch (block) {
        .text => |text| text.len > 0,
        .skill_text => |skill| skill.text.len > 0,
        .image => message.role == .user and !message.mid_system,
        .tool_result => message.role == .user and !message.mid_system,
        .tool_call => message.role == .assistant and !message.mid_system,
        .thinking => |thinking| message.role == .assistant and !message.mid_system and
            message.producer.compatible_for(target) and
            thinking.signer() == .anthropic,
        .redacted_thinking => message.role == .assistant and !message.mid_system and
            message.producer.compatible_for(target),
        .tool_addition, .tool_removal => message.mid_system and inline_tools_ok,
        .compaction => |comp| blk: {
            if (message.role != .assistant or message.mid_system) break :blk false;
            if (native_compaction(comp, message.producer, target, compaction_ok)) {
                break :blk true;
            }
            break :blk comp.content.len > 0;
        },
    };
}

fn native_compaction(
    comp: types.CompactionBlock,
    producer: types.Producer,
    target: types.Producer,
    compaction_ok: bool,
) bool {
    if (!compaction_ok or !producer.compatible_for(target)) return false;
    const sig = std.mem.trim(u8, comp.signature, " \t\r\n");
    return sig.len > 0 and sig[0] != '{';
}

fn is_non_markable(block: Block) bool {
    return switch (block) {
        .thinking, .redacted_thinking, .tool_addition, .tool_removal, .compaction => true,
        else => false,
    };
}

/// Maps a wire tool name back to a tool offered in `request.tools` or in an inline `tool_addition`.
pub fn tool_name_of_request(
    identity: Identity,
    request: *const Request,
    wire: []const u8,
) []const u8 {
    if (identity == .api) return wire;
    const direct = tool_name_of(identity, request.tools, wire);
    if (!std.mem.eql(u8, direct, wire)) return direct;
    for (request.messages) |message| {
        for (message.blocks) |block| {
            if (block != .tool_addition) continue;
            const name = block.tool_addition.name;
            if (std.mem.startsWith(u8, name, MCP_PREFIX)) {
                if (std.mem.eql(u8, wire, name)) return name;
            } else if (wire.len == CLAUDE_CODE_TOOL_PREFIX.len + name.len and
                std.mem.startsWith(u8, wire, CLAUDE_CODE_TOOL_PREFIX) and
                std.mem.endsWith(u8, wire, name))
            {
                return name;
            }
        }
    }
    return wire;
}

/// Who the body says the caller is: the API caller, or Claude Code (the Claude subscription
/// login answers only Claude Code's requests).
pub const Identity = enum { api, claude_code };

/// Claude Code's system block, before ymir's system text.
pub const CLAUDE_CODE_SYSTEM = "You are Claude Code, Anthropic's official CLI for Claude.";
/// Claude Code's names of ymir's tools, on the wire only: a tool name that does not start
/// with `MCP_PREFIX` gets it.
pub const CLAUDE_CODE_TOOL_PREFIX = "mcp__ymir__";
const MCP_PREFIX = "mcp__";

/// The tool name that a call of the model names as `wire`: only the name of a tool that the
/// request offered, else `wire` itself.
pub fn tool_name_of(
    identity: Identity,
    tools: []const types.ToolSchema,
    wire: []const u8,
) []const u8 {
    switch (identity) {
        .api => return wire,
        .claude_code => for (tools) |tool| {
            if (std.mem.startsWith(u8, tool.name, MCP_PREFIX)) {
                if (std.mem.eql(u8, wire, tool.name)) return tool.name;
            } else if (wire.len == CLAUDE_CODE_TOOL_PREFIX.len + tool.name.len and
                std.mem.startsWith(u8, wire, CLAUDE_CODE_TOOL_PREFIX) and
                std.mem.endsWith(u8, wire, tool.name))
            {
                return tool.name;
            }
        },
    }
    return wire;
}

fn write_tool_name(w: *Writer, name: []const u8, identity: Identity) Writer.Error!void {
    switch (identity) {
        .api => try codec.write_string(w, name),
        .claude_code => {
            if (std.mem.startsWith(u8, name, MCP_PREFIX)) return codec.write_string(w, name);
            try w.writeAll("\"" ++ CLAUDE_CODE_TOOL_PREFIX);
            try codec.write_string_inner(w, name);
            try w.writeByte('"');
        },
    }
}

/// Whether a body may send strict tools: `refused` after the model refused them with a 400
/// (`recover.refused_feature`).
pub const StrictTools = enum { offered, refused };

/// Whether the request needs the `thinking-display-updates-2026-08-18` beta header.
pub fn needs_thinking_updates_beta(request: *const Request, refused: recover.Features) bool {
    return current(request.model) and
        request.thinking != .off and
        request.thinking_display == .updates and
        !refused.contains(.thinking_display);
}

/// Writes the request body in one pass, in a fixed member order: the same request gives the
/// same bytes. `scratch` holds the turn layout and the strict schemas.
pub fn build_body(
    w: *Writer,
    scratch: std.mem.Allocator,
    request: *const Request,
    identity: Identity,
    target: types.Producer,
    refused: recover.Features,
) BuildError!void {
    const model = request.model;
    const is_adaptive = adaptive(model);
    const strict_tools: StrictTools = if (refused.contains(.strict_tools)) .refused else .offered;
    const budget: u32 = if (is_adaptive or request.thinking == .off)
        0
    else
        budget_of(request.effort);
    var max_tokens: u32 = request.max_output orelse (if (is_adaptive)
        OUTPUT_ADAPTIVE
    else
        OUTPUT_BUDGET_MODEL);
    if (budget > 0) max_tokens = @max(request.max_output orelse 0, budget + OUTPUT_OVER_BUDGET);

    try w.writeAll("{\"model\":");
    try codec.write_string(w, model);
    try w.print(",\"max_tokens\":{d},\"stream\":true", .{max_tokens});
    if (request.speed == .fast and !refused.contains(.fast_mode) and supports_fast(model)) {
        try w.writeAll(",\"speed\":\"fast\"");
    }
    const display: []const u8 = if (current(model) and !refused.contains(.thinking_display))
        switch (request.thinking_display) {
            .omitted => ",\"display\":\"omitted\"",
            .summarized => ",\"display\":\"summarized\"",
            .updates => ",\"display\":\"updates\"",
        }
    else
        "";
    if (is_adaptive and request.thinking == .adaptive) {
        try w.print(",\"thinking\":{{\"type\":\"adaptive\"{s}}}", .{display});
        if (request.effort) |effort|
            try w.print(",\"output_config\":{{\"effort\":\"{t}\"}}", .{effort});
    } else if (budget > 0) {
        try w.print(
            ",\"thinking\":{{\"type\":\"enabled\",\"budget_tokens\":{d}{s}}}",
            .{ budget, display },
        );
    }
    const cache = if (request.cache_long) CACHE_LONG else CACHE_SHORT;
    try write_system(w, request.system, cache, identity);
    try write_tools(w, scratch, request, cache, identity, strict_tools);
    try write_messages(w, scratch, request, cache, identity, target, refused);
    if (request.compaction) |comp_req| {
        if (!refused.contains(.compaction) and supports_compaction(model)) {
            try w.writeAll(",\"compaction\":{\"type\":\"summarize\"");
            if (comp_req.instructions.len > 0) {
                try w.writeAll(",\"instructions\":");
                try codec.write_string(w, comp_req.instructions);
            }
            try w.writeByte('}');
        }
    } else if (needs_context_management_beta(request, refused)) {
        try write_context_management(w, request.context_management);
    }
    try w.writeByte('}');
}

fn write_context_management(w: *Writer, cm: types.ContextManagement) Writer.Error!void {
    try w.writeAll(",\"context_management\":{\"edits\":[");
    var count: u32 = 0;
    // Anthropic requires clear_thinking_20251015 to come before clear_tool_uses_20250919.
    if (cm.clear_thinking_keep_turns > 0) {
        if (count > 0) try w.writeByte(',');
        if (cm.clear_thinking_keep_turns == std.math.maxInt(u32)) {
            try w.writeAll("{\"type\":\"clear_thinking_20251015\",\"keep\":\"all\"}");
        } else {
            try w.print(
                "{{\"type\":\"clear_thinking_20251015\"," ++
                    "\"keep\":{{\"type\":\"thinking_turns\",\"value\":{d}}}}}",
                .{cm.clear_thinking_keep_turns},
            );
        }
        count += 1;
    }
    if (cm.clear_tool_uses_trigger > 0) {
        if (count > 0) try w.writeByte(',');
        try w.print(
            "{{\"type\":\"clear_tool_uses_20250919\"," ++
                "\"trigger\":{{\"type\":\"input_tokens\",\"value\":{d}}}," ++
                "\"keep\":{{\"type\":\"tool_uses\",\"value\":{d}}}," ++
                "\"clear_at_least\":{{\"type\":\"input_tokens\",\"value\":{d}}}}}",
            .{ cm.clear_tool_uses_trigger, cm.clear_tool_uses_keep, cm.clear_tool_uses_at_least },
        );
    }
    try w.writeAll("]}");
}

fn write_system(
    w: *Writer,
    system: types.System,
    cache: []const u8,
    identity: Identity,
) Writer.Error!void {
    const identity_text = switch (identity) {
        .api => "",
        .claude_code => CLAUDE_CODE_SYSTEM,
    };
    if (system.is_empty() and identity_text.len == 0) return;
    // The breakpoint ends the stable head: the tail differs per session, and a breakpoint
    // after it would give every new session a full cache write.
    try w.writeAll(",\"system\":[");
    if (identity_text.len > 0) {
        try w.writeAll("{\"type\":\"text\",\"text\":");
        try codec.write_string(w, identity_text);
        if (system.is_empty()) try w.writeAll(cache);
        try w.writeByte('}');
        if (!system.is_empty()) try w.writeByte(',');
    }
    if (system.head.len > 0) {
        try w.writeAll("{\"type\":\"text\",\"text\":");
        try codec.write_string(w, system.head);
        try w.writeAll(cache);
        try w.writeByte('}');
        if (system.tail.len > 0) try w.writeByte(',');
    }
    if (system.tail.len > 0) {
        try w.writeAll("{\"type\":\"text\",\"text\":");
        try codec.write_string(w, system.tail);
        if (system.head.len == 0) try w.writeAll(cache);
        try w.writeByte('}');
    }
    try w.writeByte(']');
}

fn write_tool_definition(
    w: *Writer,
    scratch: std.mem.Allocator,
    tool: types.ToolSchema,
    identity: Identity,
    model: []const u8,
    allow_strict: bool,
    cache_suffix: []const u8,
) BuildError!bool {
    const eager = if (current(model)) "\"eager_input_streaming\":true," else "";
    var schema = tool.schema;
    var strict = false;
    if (allow_strict and tool.strict) {
        if (try strict_schema(scratch, tool.schema)) |out| {
            schema = out;
            strict = true;
        }
    }
    try w.writeAll("{\"name\":");
    try write_tool_name(w, tool.name, identity);
    try w.writeAll(",\"description\":");
    try codec.write_string(w, tool.description);
    try w.print(",{s}{s}\"input_schema\":", .{ eager, if (strict) "\"strict\":true," else "" });
    try w.writeAll(schema);
    if (cache_suffix.len > 0) try w.writeAll(cache_suffix);
    try w.writeByte('}');
    return strict;
}

fn write_tools(
    w: *Writer,
    scratch: std.mem.Allocator,
    request: *const Request,
    cache: []const u8,
    identity: Identity,
    strict_tools: StrictTools,
) BuildError!void {
    if (request.tools.len == 0) return;
    const system_none = request.system.is_empty() and identity == .api;
    const model_strict = current(request.model) and strict_tools == .offered;
    var strict_count: u32 = 0;
    try w.writeAll(",\"tools\":[");
    for (request.tools, 0..) |tool, index| {
        if (index > 0) try w.writeByte(',');
        const suffix = if (index == request.tools.len - 1 and system_none) cache else "";
        const used_strict = try write_tool_definition(
            w,
            scratch,
            tool,
            identity,
            request.model,
            model_strict and strict_count < STRICT_TOOLS_MAX,
            suffix,
        );
        if (used_strict) strict_count += 1;
        assert(strict_count <= STRICT_TOOLS_MAX);
        assert(strict_count <= index + 1);
    }
    try w.writeByte(']');
}

fn write_messages(
    w: *Writer,
    scratch: std.mem.Allocator,
    request: *const Request,
    cache: []const u8,
    identity: Identity,
    target: types.Producer,
    refused: recover.Features,
) BuildError!void {
    // Lay out the turns first: one message per role turn, so the marks can name a part.
    const mid_sys_ok = supports_mid_system(request.model);
    const inline_tools_ok = supports_inline_tools(request.model) and
        !refused.contains(.inline_tools);
    const compaction_ok = supports_compaction(request.model) and !refused.contains(.compaction);
    const model_strict = current(request.model) and !refused.contains(.strict_tools);
    var parts: std.ArrayList(Part) = .empty;
    defer parts.deinit(scratch);
    var turns: std.ArrayList(Turn) = .empty;
    defer turns.deinit(scratch);
    var marks: [types.CACHE_MARKS_MAX]u32 = undefined;
    var mark_count: u32 = 0;
    if (request.messages.len > PARTS_MAX) return error.TooManyParts;
    for (request.messages, 0..) |message, message_index| {
        const wire_role: WireRole = if (message.mid_system and mid_sys_ok)
            .system
        else if (message.role == .user)
            .user
        else
            .assistant;
        if (message.blocks.len > PARTS_MAX - parts.items.len) return error.TooManyParts;
        const before_parts = parts.items.len;
        for (message.blocks, 0..) |block, block_index| {
            if (!sent(message, target, block, inline_tools_ok, compaction_ok)) continue;
            try parts.append(
                scratch,
                .{ .message = @intCast(message_index), .block = @intCast(block_index) },
            );
        }
        const added = parts.items.len - before_parts;
        // Skip empty mid_system turns (for example, when inline tools were refused).
        if (message.mid_system and added == 0) continue;
        if (turns.items.len == 0 or turns.items[turns.items.len - 1].role != wire_role) {
            try turns.append(
                scratch,
                .{ .role = wire_role, .first = @intCast(before_parts), .count = @intCast(added) },
            );
        } else {
            turns.items[turns.items.len - 1].count += @intCast(added);
        }
        const turn = &turns.items[turns.items.len - 1];
        const marked = message.cache or std.mem.findScalar(
            u32,
            request.cache_marks,
            @intCast(message_index),
        ) != null;
        if (marked and mark_count < types.CACHE_MARKS_MAX and turn.count > 0) {
            const last = parts.items[parts.items.len - 1];
            // A breakpoint on a thinking or inline-tool block is refused.
            if (!is_non_markable(request.messages[last.message].blocks[last.block])) {
                marks[mark_count] = @intCast(parts.items.len - 1);
                mark_count += 1;
            }
        }
    }
    assert(parts.items.len <= PARTS_MAX);
    assert(mark_count <= marks.len);
    try w.writeAll(",\"messages\":[");
    for (turns.items, 0..) |turn, turn_index| {
        if (turn_index > 0) try w.writeByte(',');
        try w.writeAll(switch (turn.role) {
            .user => "{\"role\":\"user\",\"content\":[",
            .assistant => "{\"role\":\"assistant\",\"content\":[",
            .system => "{\"role\":\"system\",\"content\":[",
        });
        const last_turn = turn_index == turns.items.len - 1;
        if (turn.count == 0) {
            try w.writeAll("{\"type\":\"text\",\"text\":\"(empty)\"");
            if (last_turn) try w.writeAll(cache);
            try w.writeByte('}');
        }
        for (0..turn.count) |offset| {
            if (offset > 0) try w.writeByte(',');
            const part_index: u32 = turn.first + @as(u32, @intCast(offset));
            assert(part_index < parts.items.len);
            const part = parts.items[part_index];
            const message = request.messages[part.message];
            const blk = message.blocks[part.block];
            var marked = last_turn and offset == turn.count - 1 and !is_non_markable(blk);
            if (std.mem.findScalar(u32, marks[0..mark_count], part_index) != null) marked = true;
            const native_comp = if (blk == .compaction)
                native_compaction(blk.compaction, message.producer, target, compaction_ok)
            else
                false;
            try write_block(
                w,
                scratch,
                blk,
                if (marked) cache else "",
                identity,
                request.model,
                model_strict,
                native_comp,
            );
        }
        try w.writeAll("]}");
    }
    try w.writeByte(']');
}

/// An image block without its closing brace.
fn write_image_open(w: *Writer, image: types.Image) Writer.Error!void {
    try w.writeAll("{\"type\":\"image\",\"source\":{\"type\":\"base64\",\"media_type\":");
    try codec.write_string(w, image.media_type);
    try w.writeAll(",\"data\":");
    try codec.write_string(w, image.data);
    try w.writeByte('}');
}

pub fn write_image(w: *Writer, image: types.Image) Writer.Error!void {
    try write_image_open(w, image);
    try w.writeByte('}');
}

/// One content block; `cache` goes before its closing brace.
fn write_block(
    w: *Writer,
    scratch: std.mem.Allocator,
    block: Block,
    cache: []const u8,
    identity: Identity,
    model: []const u8,
    model_strict: bool,
    native_comp: bool,
) BuildError!void {
    switch (block.wire_text()) {
        .skill_text => unreachable,
        .text => |text| {
            try w.writeAll("{\"type\":\"text\",\"text\":");
            try codec.write_string(w, text);
        },
        .image => |image| try write_image_open(w, image),
        .thinking => |thinking| {
            try w.writeAll("{\"type\":\"thinking\",\"thinking\":");
            try codec.write_string(w, thinking.text);
            try w.writeAll(",\"signature\":");
            try codec.write_string(w, thinking.signature);
        },
        .redacted_thinking => |data| {
            try w.writeAll("{\"type\":\"redacted_thinking\",\"data\":");
            try codec.write_string(w, data);
        },
        .compaction => |comp| {
            if (native_comp) {
                try w.writeAll("{\"type\":\"compaction\",\"content\":");
                try codec.write_string(w, comp.content);
                try w.writeAll(",\"signature\":");
                try codec.write_string(w, comp.signature);
            } else {
                try w.writeAll("{\"type\":\"text\",\"text\":");
                try codec.write_string(w, comp.content);
            }
        },
        .tool_call => |call| {
            try w.writeAll("{\"type\":\"tool_use\",\"id\":");
            try codec.write_string(w, call.id);
            try w.writeAll(",\"name\":");
            try write_tool_name(w, call.name, identity);
            try w.writeAll(",\"input\":");
            try w.writeAll(if (call.args_json.len > 0) call.args_json else "{}");
        },
        .tool_result => |result| {
            try w.writeAll("{\"type\":\"tool_result\",\"tool_use_id\":");
            try codec.write_string(w, result.call_id);
            try w.writeAll(",\"content\":[");
            var img_index: usize = 0;
            for (result.parts, 0..) |part, index| {
                if (index > 0) try w.writeByte(',');
                switch (part) {
                    .text => |text| {
                        try w.writeAll("{\"type\":\"text\",\"text\":");
                        try codec.write_string(w, if (text.len > 0) text else "(no output)");
                        try w.writeByte('}');
                    },
                    .image => |image| {
                        img_index += 1;
                        if (image.label.len > 0) {
                            try w.writeAll("{\"type\":\"text\",\"text\":\"[");
                            try w.print("{d}] ", .{img_index});
                            try codec.write_string_inner(w, image.label);
                            try w.writeAll("\"},");
                        }
                        try write_image(w, image);
                    },
                }
            }
            if (result.parts.len == 0)
                try w.writeAll("{\"type\":\"text\",\"text\":\"(no output)\"}");
            try w.writeByte(']');
            if (result.is_error) try w.writeAll(",\"is_error\":true");
        },
        .tool_addition => |tool| {
            try w.writeAll(
                "{\"type\":\"tool_addition\"," ++
                    "\"tool\":{\"type\":\"tool_definition\",\"definition\":",
            );
            _ = try write_tool_definition(w, scratch, tool, identity, model, model_strict, "");
            try w.writeByte('}');
        },
        .tool_removal => |name| {
            try w.writeAll(
                "{\"type\":\"tool_removal\"," ++
                    "\"tool\":{\"type\":\"tool_reference\",\"name\":",
            );
            try write_tool_name(w, name, identity);
            try w.writeByte('}');
        },
    }
    try w.writeAll(cache);
    try w.writeByte('}');
}

/// The schema as a strict tool's input schema, or null when it is not strict as it is: the
/// root an object whose properties are all required scalars (or arrays of them), with no
/// keyword that strict mode refuses. It gets `"additionalProperties":false` by a text edit,
/// so the same schema gives the same bytes.
pub fn strict_schema(
    scratch: std.mem.Allocator,
    schema: []const u8,
) std.mem.Allocator.Error!?[]const u8 {
    const text = std.mem.trim(u8, schema, " \t\r\n");
    if (text.len < 2 or text[0] != '{') return null;
    var doc = Document.parse(scratch, text) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer doc.deinit(scratch);
    const root: Document.Index = .root;
    if (schema_type(&doc, root) != .object) return null;
    if (!keys_ok(&doc, root, true)) return null;
    const required = stream.get(&doc, root, "required");
    if (stream.get(&doc, root, "properties")) |properties| {
        if (doc.tag(properties) != .object) return null;
        for (0..doc.len(properties)) |position| {
            const property = doc.member(properties, @intCast(position));
            if (!listed(&doc, required, property.name)) return null;
            if (doc.tag(property.value) != .object or !keys_ok(&doc, property.value, false))
                return null;
            const kind = schema_type(&doc, property.value);
            if (kind == .array) {
                const items = stream.get(&doc, property.value, "items") orelse return null;
                if (doc.tag(items) != .object or !keys_ok(&doc, items, false)) return null;
                if (!scalar(schema_type(&doc, items))) return null;
            } else if (!scalar(kind)) return null;
        }
    }
    if (stream.get(&doc, root, "additionalProperties")) |extra| {
        if (doc.tag(extra) != .false) return null;
        return text;
    }
    const inner = std.mem.trim(u8, text[1..], " \t\r\n");
    if (inner.len <= 1) return "{\"additionalProperties\":false}";
    return try std.mem.concat(scratch, u8, &.{ "{\"additionalProperties\":false,", text[1..] });
}

/// The JSON Schema types that strict mode reads; null for another type or none.
const SchemaType = enum { string, integer, number, boolean, array, object };

fn schema_type(doc: *const Document, node: Document.Index) ?SchemaType {
    return std.meta.stringToEnum(SchemaType, stream.string(doc, stream.get(doc, node, "type")));
}

fn scalar(kind: ?SchemaType) bool {
    return switch (kind orelse return false) {
        .string, .integer, .number, .boolean => true,
        .array, .object => false,
    };
}

fn listed(doc: *const Document, list: ?Document.Index, name: []const u8) bool {
    const index = list orelse return false;
    if (doc.tag(index) != .array) return false;
    for (0..doc.len(index)) |position| {
        if (std.mem.eql(u8, stream.string(doc, doc.element(index, @intCast(position))), name))
            return true;
    }
    return false;
}

/// How strict mode treats a schema keyword. A keyword that is not in `SCHEMA_KEYS` passes.
const SchemaKey = enum { refused, min_items, nested };

const SCHEMA_KEYS = std.StaticStringMap(SchemaKey).initComptime(.{
    .{
        "minimum",
        .refused,
    },
    .{ "maximum", .refused },
    .{ "exclusiveMinimum", .refused },
    .{
        "exclusiveMaximum",
        .refused,
    },
    .{ "multipleOf", .refused },
    .{ "maxItems", .refused },
    .{
        "uniqueItems",
        .refused,
    },
    .{ "minContains", .refused },
    .{ "maxContains", .refused },
    .{
        "minProperties",
        .refused,
    },
    .{ "maxProperties", .refused },
    .{ "minLength", .refused },
    .{
        "maxLength",
        .refused,
    },
    .{ "pattern", .refused },
    .{ "format", .refused },
    .{
        "$ref",
        .refused,
    },
    .{ "$defs", .refused },
    .{ "definitions", .refused },
    .{
        "allOf",
        .refused,
    },
    .{ "anyOf", .refused },
    .{ "oneOf", .refused },
    .{
        "not",
        .refused,
    },
    .{ "if", .refused },
    .{ "then", .refused },
    .{
        "else",
        .refused,
    },
    .{ "patternProperties", .refused },
    .{ "dependentSchemas", .refused },
    .{
        "dependencies",
        .refused,
    },
    .{ "unevaluatedProperties", .refused },
    .{ "propertyNames", .refused },
    .{
        "contains",
        .refused,
    },
    .{ "prefixItems", .refused },
    .{ "const", .refused },
    .{
        "default",
        .refused,
    },
    .{ "minItems", .min_items },
    .{ "properties", .nested },
    .{ "required", .nested },
    .{ "additionalProperties", .nested },
});

/// A schema node that strict mode takes: no refused keyword, nested objects only at the root.
fn keys_ok(doc: *const Document, node: Document.Index, root: bool) bool {
    for (0..doc.len(node)) |position| {
        const entry = doc.member(node, @intCast(position));
        switch (SCHEMA_KEYS.get(entry.name) orelse continue) {
            .refused => return false,
            .min_items => {
                const value = stream.integer(doc, entry.value) orelse return false;
                if (value > 1) return false;
            },
            .nested => if (!root) return false,
        }
    }
    return true;
}

// Stream events

/// The stop reasons the parser tells apart; `refusal` and `sensitive` are errors.
const StopType = enum {
    end_turn,
    tool_use,
    max_tokens,
    model_context_window_exceeded,
    compaction,
    refusal,
    sensitive,
};

/// The event types of the stream that the parser reads; it skips the others.
const EventType = enum {
    message_start,
    content_block_start,
    content_block_delta,
    content_block_stop,
    message_delta,
    @"error",
};

/// The content block types that start an event.
const BlockType = enum { tool_use, thinking, redacted_thinking, compaction };

/// The delta types that carry content.
const DeltaType = enum {
    text_delta,
    thinking_delta,
    signature_delta,
    input_json_delta,
    compaction_delta,
};
/// The `type` member of a node as one of the enum's tags; null for another text.
fn type_of(comptime T: type, doc: *const Document, node: ?Document.Index) ?T {
    return std.meta.stringToEnum(T, stream.string(doc, stream.get(doc, node, "type")));
}

/// One SSE frame's data into events.
pub fn parse(state: *stream.State, frame: []const u8) stream.Error!void {
    const doc = (try state.parse(frame)) orelse return;
    const root: Document.Index = .root;
    switch (type_of(EventType, &doc, root) orelse return) {
        .message_start => {
            const usage = stream.get(&doc, stream.get(&doc, root, "message"), "usage");
            state.usage = usage_of(&doc, usage);
            try state.emit(.{ .usage = state.usage });
        },
        .content_block_start => {
            const block = stream.get(&doc, root, "content_block");
            switch (type_of(BlockType, &doc, block) orelse return) {
                .tool_use => {
                    const index = stream.small_index(
                        &doc,
                        stream.get(&doc, root, "index"),
                    ) orelse return;
                    const id = stream.string(&doc, stream.get(&doc, block, "id"));
                    const name = stream.string(&doc, stream.get(&doc, block, "name"));
                    try state.tool_start(index, id, name);
                },
                .thinking => try state.emit(.thinking_start),
                .redacted_thinking => try state.emit(
                    .{ .redacted_thinking = stream.string(&doc, stream.get(&doc, block, "data")) },
                ),
                .compaction => {
                    try state.emit(.compaction_start);
                    const content = stream.string(&doc, stream.get(&doc, block, "content"));
                    if (content.len > 0) try state.emit(.{ .compaction_delta = content });
                    const sig = stream.string(&doc, stream.get(&doc, block, "signature"));
                    if (sig.len > 0) try state.emit(.{ .signature = sig });
                },
            }
        },
        .content_block_delta => {
            const delta = stream.get(&doc, root, "delta");
            // Empty deltas (progress markers) carry nothing.
            switch (type_of(DeltaType, &doc, delta) orelse return) {
                .text_delta => {
                    const text = stream.string(&doc, stream.get(&doc, delta, "text"));
                    if (text.len > 0) try state.emit(.{ .text_delta = text });
                },
                .thinking_delta => {
                    const text = stream.string(&doc, stream.get(&doc, delta, "thinking"));
                    if (text.len > 0) try state.emit(.{ .thinking_delta = text });
                },
                .compaction_delta => {
                    const text = stream.string(&doc, stream.get(&doc, delta, "content"));
                    if (text.len > 0) try state.emit(.{ .compaction_delta = text });
                },
                .signature_delta => try state.emit(
                    .{ .signature = stream.string(&doc, stream.get(&doc, delta, "signature")) },
                ),
                .input_json_delta => {
                    const index = stream.small_index(
                        &doc,
                        stream.get(&doc, root, "index"),
                    ) orelse return;
                    try state.tool_args(
                        index,
                        stream.string(&doc, stream.get(&doc, delta, "partial_json")),
                    );
                },
            }
        },
        .content_block_stop => {
            const index = stream.small_index(&doc, stream.get(&doc, root, "index")) orelse return;
            try state.tool_end(index, null);
        },
        .message_delta => try message_delta(state, &doc),
        .@"error" => {
            const failure = stream.get(&doc, root, "error");
            const error_kind = stream.string(&doc, stream.get(&doc, failure, "type"));
            const message = stream.string(&doc, stream.get(&doc, failure, "message"));
            try state.fail(
                class_of_error(error_kind, message),
                try state.print("{s}: {s}", .{ error_kind, message }),
            );
        },
    }
}
/// The usage and the stop reason of a `message_delta` event.
fn message_delta(state: *stream.State, doc: *const Document) stream.Error!void {
    const root: Document.Index = .root;
    const usage = stream.get(doc, root, "usage");
    if (stream.integer(doc, stream.get(doc, usage, "output_tokens"))) |_| {
        state.usage.output = stream.count(doc, stream.get(doc, usage, "output_tokens"));
        state.usage.reported.output = true;
        try state.emit(.{ .usage = state.usage });
    }
    const delta = stream.get(doc, root, "delta");
    const reason = stream.string(doc, stream.get(doc, delta, "stop_reason"));
    if (reason.len == 0) return;
    // Another reason (stop_sequence, pause_turn) ends the turn.
    const stop: types.StopReason = switch (std.meta.stringToEnum(
        StopType,
        reason,
    ) orelse .end_turn) {
        .tool_use => .tool_use,
        .max_tokens, .model_context_window_exceeded => .length,
        // A refusal is an error, not a stop.
        .refusal => {
            const why = stream.string(
                doc,
                stream.get(doc, stream.get(doc, delta, "stop_details"), "explanation"),
            );
            const text = if (why.len > 0) why else "the model refused to complete the request";
            return state.fail(.permanent, try state.print("refusal: {s}", .{text}));
        },
        .sensitive => return state.fail(
            .permanent,
            "sensitive: the provider stopped the answer (content flagged by its safety filters)",
        ),
        .end_turn, .compaction => .end_turn,
    };
    try state.tool_end_all();
    try state.emit(.{ .stop = stop });
}

/// The `error` event types that a retry can mend; another type is fatal.
const RETRYABLE_KINDS = std.StaticStringMap(void).initComptime(.{
    .{"overloaded_error"}, .{"rate_limit_error"}, .{"api_error"}, .{"timeout_error"},
});

/// The class of an `error` event by its type and message.
fn class_of_error(kind: []const u8, message: []const u8) types.FailClass {
    if (recover.is_request_too_large(0, kind) or recover.is_request_too_large(0, message)) {
        return .permanent;
    }
    if (RETRYABLE_KINDS.has(kind) or
        recover.is_transient_text(kind) or
        recover.is_transient_text(message)) return .transient;
    return .permanent;
}

/// The usage of `message_start`: `input_tokens` is already the uncached part.
pub fn usage_of(doc: *const Document, usage: ?Document.Index) types.Usage {
    var out: types.Usage = .{};
    out.input = stream.count(doc, stream.get(doc, usage, "input_tokens"));
    out.output = stream.count(doc, stream.get(doc, usage, "output_tokens"));
    out.cache_read = stream.count(doc, stream.get(doc, usage, "cache_read_input_tokens"));
    out.cache_write = stream.count(doc, stream.get(doc, usage, "cache_creation_input_tokens"));
    const creation = stream.get(doc, usage, "cache_creation");
    out.cache_write_1h = @min(
        stream.count(doc, stream.get(doc, creation, "ephemeral_1h_input_tokens")),
        out.cache_write,
    );
    out.reported.input = stream.integer(doc, stream.get(doc, usage, "input_tokens")) != null;
    out.reported.output = stream.integer(doc, stream.get(doc, usage, "output_tokens")) != null;
    out.reported.cache_read = stream.integer(
        doc,
        stream.get(doc, usage, "cache_read_input_tokens"),
    ) != null;
    out.reported.cache_write = stream.integer(
        doc,
        stream.get(doc, usage, "cache_creation_input_tokens"),
    ) != null;
    assert(out.cache_write_1h <= out.cache_write);
    return out;
}

const testing = std.testing;

test "providers anthropic: SSE errors handle transient markers and request_too_large" {
    var state: stream.State = .init(testing.allocator);
    defer state.deinit();

    try state.begin();
    try parse(
        &state,
        "{\"type\":\"error\",\"error\":{\"type\":\"upstream_error\"," ++
            "\"message\":\"upstream SSE disconnect\"}}",
    );
    try testing.expectEqual(@as(usize, 1), state.events.items.len);
    try testing.expectEqual(types.FailClass.transient, state.events.items[0].@"error".class);

    var state2: stream.State = .init(testing.allocator);
    defer state2.deinit();
    try state2.begin();
    try parse(
        &state2,
        "{\"type\":\"error\",\"error\":{\"type\":\"request_too_large\"," ++
            "\"message\":\"Request exceeds max size\"}}",
    );
    try testing.expectEqual(@as(usize, 1), state2.events.items.len);
    try testing.expectEqual(types.FailClass.permanent, state2.events.items[0].@"error".class);
}
