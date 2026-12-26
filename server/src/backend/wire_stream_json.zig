//! Layer 3 pure wire adapter for Claude Code (`stream-json` on stdio).
//! No I/O happens here: callers feed commands into `encode` and stdout/stderr lines into
//! `decode` / `stderr_line`, and receive normalized `wire.Event`s and outbound lines.

const StreamJsonAdapter = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const wire = @import("wire.zig");

pub const DEFAULT_TOOL_NAME = "mcp__ymir__codemode";
pub const MCP_CONNECT_ERROR = "codemode MCP server did not connect";

/// Closed set of top-level `type` values on Claude Code stream-json stdout lines.
const LineType = enum {
    system,
    stream_event,
    assistant,
    user,
    control_request,
    control_response,
    rate_limit_event,
    result,
};

const SystemSubtype = enum {
    init,
    status,
};

const SystemStatus = enum {
    requesting,
};

const StreamEventType = enum {
    message_start,
    content_block_delta,
    message_delta,
    message_stop,
};

const DeltaType = enum {
    text_delta,
    thinking_delta,
};

const ContentBlockType = enum {
    tool_use,
    tool_result,
    text,
};

const ControlRequestSubtype = enum {
    can_use_tool,
};

const ControlResponseSubtype = enum {
    success,
    @"error",
};

const StopReason = enum {
    tool_use,
    max_tokens,
    end_turn,
    stop_sequence,
};

const ResultSubtype = enum {
    success,
};

const McpStatus = enum {
    connected,
};

const RateLimitStatusWire = enum {
    allowed,
    allowed_warning,
    rejected,
};

gpa: Allocator,
tool_name: []u8,
session_id: []u8 = &.{},
model: []u8 = &.{},
control_seq: u64 = 0,
interrupt_pending: bool = false,
message_open: bool = false,
stream_stop_reason: wire.MessageStop = .stop,
msg_usage: wire.UsageEvent = .{},
msg_has_usage: bool = false,
msg_ttft_ms: ?i64 = null,
msg_model: []u8 = &.{},
last_req_input: u64 = 0,
last_req_cache_read: u64 = 0,
last_req_cache_write: u64 = 0,
context_window: u64 = 0,
/// `request_id` -> raw JSON `input` object saved from `can_use_tool` for `updatedInput`.
pending_asks: std.hash_map.String([]u8) = .empty,
/// `request_id` -> requested model id saved from outbound `set_model`.
pending_set_model: std.hash_map.String([]u8) = .empty,
/// `tool_use_id` -> normalized tool name.
open_tools: std.hash_map.String([]u8) = .empty,

pub fn init(gpa: Allocator, tool_name: []const u8) Allocator.Error!StreamJsonAdapter {
    const name = if (tool_name.len > 0) tool_name else DEFAULT_TOOL_NAME;
    return .{
        .gpa = gpa,
        .tool_name = try gpa.dupe(u8, name),
    };
}

pub fn deinit(self: *StreamJsonAdapter) void {
    self.gpa.free(self.tool_name);
    if (self.session_id.len > 0) self.gpa.free(self.session_id);
    if (self.model.len > 0) self.gpa.free(self.model);
    if (self.msg_model.len > 0) self.gpa.free(self.msg_model);
    free_string_map(self.gpa, &self.pending_asks);
    free_string_map(self.gpa, &self.pending_set_model);
    free_string_map(self.gpa, &self.open_tools);
    self.* = undefined;
}

pub fn current_session_id(self: *const StreamJsonAdapter) []const u8 {
    return self.session_id;
}

pub fn current_model(self: *const StreamJsonAdapter) []const u8 {
    return self.model;
}

pub fn has_pending_set_model(self: *const StreamJsonAdapter) bool {
    return self.pending_set_model.count() > 0;
}

/// Pure encoder: turns one normalized command into outbound stream-json lines and/or local events.
pub fn encode(
    self: *StreamJsonAdapter,
    arena: Allocator,
    cmd: wire.Command,
) Allocator.Error!wire.Output {
    var lines: std.ArrayList([]const u8) = .empty;
    var events: std.ArrayList(wire.Event) = .empty;

    switch (cmd) {
        .start => |start| {
            if (start.model.len > 0) try set_owned(self.gpa, &self.model, start.model);
            if (start.@"resume".len > 0) try set_owned(self.gpa, &self.session_id, start.@"resume");
        },
        .prompt, .steer => |prompt| {
            const line = try encode_user_message(arena, prompt.blocks);
            try lines.append(arena, line);
        },
        .cancel => {
            self.control_seq += 1;
            self.interrupt_pending = true;
            var buf: std.ArrayList(u8) = .empty;
            try buf.appendSlice(arena, "{\"type\":\"control_request\",\"request_id\":\"abort-");
            try buf.print(arena, "{d}", .{self.control_seq});
            try buf.appendSlice(arena, "\",\"request\":{\"subtype\":\"interrupt\"}}");
            try lines.append(arena, buf.items);
        },
        .set_model => |sm| {
            if (sm.id.len > 0) {
                self.control_seq += 1;
                const req_id = try std.fmt.allocPrint(self.gpa, "model-{d}", .{self.control_seq});
                errdefer self.gpa.free(req_id);
                const model_copy = try self.gpa.dupe(u8, sm.id);
                errdefer self.gpa.free(model_copy);
                try self.pending_set_model.put(self.gpa, req_id, model_copy);

                var buf: std.ArrayList(u8) = .empty;
                try buf.appendSlice(arena, "{\"type\":\"control_request\",\"request_id\":");
                try wire.append_json_string(&buf, arena, req_id);
                try buf.appendSlice(arena, ",\"request\":{\"subtype\":\"set_model\",\"model\":");
                try wire.append_json_string(&buf, arena, sm.id);
                try buf.appendSlice(arena, "}}");
                try lines.append(arena, buf.items);
            }
        },
        .set_level => {
            try events.append(arena, .{
                .restart_needed = .{
                    .why = "Claude Code effort level requires a restart with --effort",
                },
            });
        },
        .permission_answer => |ans| {
            var updated_input: []const u8 = "{}";
            var owned_input: ?[]u8 = null;
            defer if (owned_input) |owned| self.gpa.free(owned);
            if (self.pending_asks.fetchRemove(ans.id)) |kv| {
                self.gpa.free(kv.key);
                owned_input = kv.value;
                updated_input = kv.value;
            }
            var buf: std.ArrayList(u8) = .empty;
            try buf.appendSlice(
                arena,
                "{\"type\":\"control_response\",\"response\":" ++
                    "{\"subtype\":\"success\",\"request_id\":",
            );
            try wire.append_json_string(&buf, arena, ans.id);
            if (ans.allow) {
                try buf.appendSlice(
                    arena,
                    ",\"response\":{\"behavior\":\"allow\",\"updatedInput\":",
                );
                try buf.appendSlice(arena, updated_input);
                try buf.appendSlice(arena, "}}}");
            } else {
                const msg = if (ans.message.len > 0) ans.message else "Denied by ymir.";
                try buf.appendSlice(arena, ",\"response\":{\"behavior\":\"deny\",\"message\":");
                try wire.append_json_string(&buf, arena, msg);
                try buf.appendSlice(arena, "}}}");
            }
            try lines.append(arena, buf.items);
        },
        .close => {
            self.interrupt_pending = false;
            self.message_open = false;
            clear_string_map(self.gpa, &self.pending_asks);
            clear_string_map(self.gpa, &self.pending_set_model);
            clear_string_map(self.gpa, &self.open_tools);
        },
    }

    return .{
        .lines = lines.items,
        .events = events.items,
    };
}

/// Pure decoder: parses one stdout JSON line into normalized events and any reply lines.
pub fn decode(
    self: *StreamJsonAdapter,
    arena: Allocator,
    line: []const u8,
) Allocator.Error!wire.Output {
    const trimmed = std.mem.trim(u8, line, " \t\r\n");
    if (trimmed.len == 0) return .{};

    var parsed = std.json.parseFromSlice(std.json.Value, arena, trimmed, .{}) catch return .{};
    defer parsed.deinit();
    const root = parsed.value;
    if (root != .object) return .{};

    // Ignore any subagent line (non-empty `parent_tool_use_id`).
    // Note: top-level lines include `"parent_tool_use_id": null`, which is NOT ignored.
    if (wire.json_str(root, "parent_tool_use_id").len > 0) return .{};

    const type_str = wire.json_str(root, "type");
    const line_type = std.meta.stringToEnum(LineType, type_str) orelse return .{};
    var events: std.ArrayList(wire.Event) = .empty;

    switch (line_type) {
        .system => try self.decode_system(arena, root, &events),
        .stream_event => try self.decode_stream_event(arena, root, &events),
        .assistant => try self.decode_assistant(arena, root, &events),
        .user => try self.decode_user(arena, root, &events),
        .control_request => try self.decode_control_request(arena, root, &events),
        .control_response => try self.decode_control_response(arena, root, &events),
        .rate_limit_event => try self.decode_rate_limit(arena, root, &events),
        .result => try self.decode_result(arena, root, &events),
    }

    return .{
        .lines = &.{},
        .events = events.items,
    };
}

/// Pure stderr handler: Claude Code does not emit auth URLs on stderr.
pub fn stderr_line(
    self: *StreamJsonAdapter,
    arena: Allocator,
    text: []const u8,
) Allocator.Error![]const wire.Event {
    _ = self;
    _ = arena;
    _ = text;
    return &.{};
}

fn decode_system(
    self: *StreamJsonAdapter,
    arena: Allocator,
    root: std.json.Value,
    events: *std.ArrayList(wire.Event),
) Allocator.Error!void {
    const sub_str = wire.json_str(root, "subtype");
    const subtype = std.meta.stringToEnum(SystemSubtype, sub_str) orelse return;
    switch (subtype) {
        .init => {
            const sid = wire.json_str(root, "session_id");
            if (sid.len > 0) try set_owned(self.gpa, &self.session_id, sid);
            const mdl = wire.json_str(root, "model");
            if (mdl.len > 0) try set_owned(self.gpa, &self.model, mdl);

            var tools_seen: std.ArrayList([]const u8) = .empty;
            if (wire.json_field(root, "tools")) |tools_val| {
                if (tools_val == .array) {
                    for (tools_val.array.items) |item| {
                        if (item == .string) {
                            try tools_seen.append(arena, try arena.dupe(u8, item.string));
                        }
                    }
                }
            }
            try events.append(arena, .{
                .tools_seen = .{ .names = tools_seen.items },
            });

            var ymir_connected = false;
            if (wire.json_field(root, "mcp_servers")) |servers_val| {
                if (servers_val == .array) {
                    for (servers_val.array.items) |srv| {
                        if (srv != .object) continue;
                        if (!std.mem.eql(u8, wire.json_str(srv, "name"), "ymir")) continue;
                        if (std.meta.stringToEnum(McpStatus, wire.json_str(srv, "status"))) |st| {
                            if (st == .connected) ymir_connected = true;
                        }
                    }
                }
            }

            if (!ymir_connected) {
                try events.append(arena, .{
                    .err = .{
                        .class = .fatal,
                        .message = MCP_CONNECT_ERROR,
                    },
                });
                return;
            }

            try events.append(arena, .{
                .ready = .{
                    .session_id = try arena.dupe(u8, self.session_id),
                    .model = try arena.dupe(u8, self.model),
                },
            });
        },
        .status => {
            const st = std.meta.stringToEnum(SystemStatus, wire.json_str(root, "status")) orelse
                return;
            switch (st) {
                .requesting => try events.append(arena, .request_start),
            }
        },
    }
}

fn decode_stream_event(
    self: *StreamJsonAdapter,
    arena: Allocator,
    root: std.json.Value,
    events: *std.ArrayList(wire.Event),
) Allocator.Error!void {
    const ev = wire.json_field(root, "event") orelse return;
    const ev_type = std.meta.stringToEnum(StreamEventType, wire.json_str(ev, "type")) orelse return;

    switch (ev_type) {
        .message_start => {
            self.message_open = true;
            self.stream_stop_reason = .stop;
            self.msg_usage = .{};
            self.msg_has_usage = false;
            self.msg_ttft_ms = wire.json_optional_i64(root, "ttft_ms");
            if (wire.json_field(ev, "message")) |msg| {
                const mdl = wire.json_str(msg, "model");
                if (mdl.len > 0) try set_owned(self.gpa, &self.msg_model, mdl);
                if (wire.json_field(msg, "usage")) |u| {
                    merge_usage(&self.msg_usage, parse_usage(u, 0));
                    self.msg_has_usage = self.msg_usage.any_reported();
                    self.record_last_request_usage(u);
                }
            }
        },
        .content_block_delta => {
            const delta = wire.json_field(ev, "delta") orelse return;
            const dt_str = wire.json_str(delta, "type");
            const delta_type = std.meta.stringToEnum(DeltaType, dt_str) orelse return;
            switch (delta_type) {
                .text_delta => {
                    const txt = wire.json_str(delta, "text");
                    if (txt.len > 0) {
                        try events.append(arena, .{ .text_delta = try arena.dupe(u8, txt) });
                    }
                },
                .thinking_delta => {
                    const th = wire.json_str(delta, "thinking");
                    if (th.len > 0) {
                        try events.append(arena, .{ .thinking_delta = try arena.dupe(u8, th) });
                    }
                },
            }
        },
        .message_delta => {
            if (wire.json_field(ev, "delta")) |delta| {
                const sr_str = wire.json_str(delta, "stop_reason");
                if (sr_str.len > 0) {
                    self.stream_stop_reason = map_stop_reason(sr_str);
                }
            }
            if (wire.json_field(ev, "usage")) |u| {
                merge_usage(&self.msg_usage, parse_usage(u, 0));
                if (self.msg_usage.any_reported()) self.msg_has_usage = true;
                self.record_last_request_usage(u);
            }
        },
        .message_stop => {
            if (!self.message_open) return;
            self.message_open = false;
            const mdl = if (self.msg_model.len > 0) self.msg_model else self.model;
            try events.append(arena, .{
                .message_end = .{
                    .stop = self.stream_stop_reason,
                    .usage = if (self.msg_has_usage) self.msg_usage else null,
                    .model = try arena.dupe(u8, mdl),
                    .ttft_ms = self.msg_ttft_ms,
                },
            });
            self.msg_usage = .{};
            self.msg_has_usage = false;
            self.msg_ttft_ms = null;
        },
    }
}

fn decode_assistant(
    self: *StreamJsonAdapter,
    arena: Allocator,
    root: std.json.Value,
    events: *std.ArrayList(wire.Event),
) Allocator.Error!void {
    const msg = wire.json_field(root, "message") orelse return;
    const mdl = wire.json_str(msg, "model");
    if (mdl.len > 0) try set_owned(self.gpa, &self.msg_model, mdl);
    if (wire.json_field(msg, "usage")) |u| {
        const usage = parse_usage(u, 0);
        if (self.message_open) {
            merge_usage(&self.msg_usage, usage);
            if (self.msg_usage.any_reported()) self.msg_has_usage = true;
        }
        self.record_last_request_usage(u);
        try events.append(arena, .{ .usage = usage });
    }
    const content = wire.json_field(msg, "content") orelse return;
    if (content != .array) return;
    for (content.array.items) |blk| {
        const bt_str = wire.json_str(blk, "type");
        const btype = std.meta.stringToEnum(ContentBlockType, bt_str) orelse continue;
        if (btype != .tool_use) continue;
        const id = wire.json_str(blk, "id");
        const raw_name = wire.json_str(blk, "name");
        const mapped_name = self.map_tool_name(raw_name);
        const args = if (wire.json_field(blk, "input")) |inp|
            try wire.stringify_json_value(arena, inp)
        else
            try arena.dupe(u8, "{}");

        if (id.len > 0) {
            try put_owned_map(self.gpa, &self.open_tools, id, mapped_name);
        }
        try events.append(arena, .{
            .tool_start = .{
                .id = try arena.dupe(u8, id),
                .name = try arena.dupe(u8, mapped_name),
                .args = args,
            },
        });
    }
}

fn decode_user(
    self: *StreamJsonAdapter,
    arena: Allocator,
    root: std.json.Value,
    events: *std.ArrayList(wire.Event),
) Allocator.Error!void {
    _ = self;
    const msg = wire.json_field(root, "message") orelse return;
    const content = wire.json_field(msg, "content") orelse return;
    if (content != .array) return;
    for (content.array.items) |blk| {
        const bt_str = wire.json_str(blk, "type");
        const btype = std.meta.stringToEnum(ContentBlockType, bt_str) orelse continue;
        if (btype != .tool_result) continue;
        const id = wire.json_str(blk, "tool_use_id");
        const is_error = wire.json_bool(blk, "is_error");
        const txt = try extract_tool_result_text(arena, wire.json_field(blk, "content"));
        try events.append(arena, .{
            .tool_end = .{
                .id = try arena.dupe(u8, id),
                .text = txt,
                .is_error = is_error,
            },
        });
    }
}

fn decode_control_request(
    self: *StreamJsonAdapter,
    arena: Allocator,
    root: std.json.Value,
    events: *std.ArrayList(wire.Event),
) Allocator.Error!void {
    const req = wire.json_field(root, "request") orelse return;
    const sub_str = wire.json_str(req, "subtype");
    const subtype = std.meta.stringToEnum(ControlRequestSubtype, sub_str) orelse return;
    switch (subtype) {
        .can_use_tool => {
            const req_id = wire.json_str(root, "request_id");
            const raw_tool = wire.json_str(req, "tool_name");
            const mapped_tool = self.map_tool_name(raw_tool);
            const raw_input = if (wire.json_field(req, "input")) |inp|
                try wire.stringify_json_value(arena, inp)
            else
                try arena.dupe(u8, "{}");

            if (req_id.len > 0) {
                try put_owned_map(self.gpa, &self.pending_asks, req_id, raw_input);
            }
            try events.append(arena, .{
                .permission = .{
                    .id = try arena.dupe(u8, req_id),
                    .tool = try arena.dupe(u8, mapped_tool),
                    .input = raw_input,
                },
            });
        },
    }
}

fn decode_control_response(
    self: *StreamJsonAdapter,
    arena: Allocator,
    root: std.json.Value,
    events: *std.ArrayList(wire.Event),
) Allocator.Error!void {
    const resp = wire.json_field(root, "response") orelse return;
    const req_id = wire.json_str(resp, "request_id");
    const pending = self.pending_set_model.fetchRemove(req_id) orelse return;
    defer self.gpa.free(pending.key);
    defer self.gpa.free(pending.value);

    const sub_str = wire.json_str(resp, "subtype");
    const subtype = std.meta.stringToEnum(ControlResponseSubtype, sub_str) orelse .@"error";
    switch (subtype) {
        .success => {
            const inner = wire.json_field(resp, "response");
            const new_model = wire.json_str(inner, "model");
            const chosen = if (new_model.len > 0) new_model else pending.value;
            try set_owned(self.gpa, &self.model, chosen);
        },
        .@"error" => {
            const err_msg = wire.json_str(resp, "error");
            const msg = if (err_msg.len > 0) err_msg else "set_model failed";
            try events.append(arena, .{
                .err = .{
                    .class = .turn,
                    .message = try arena.dupe(u8, msg),
                },
            });
        },
    }
}

fn decode_rate_limit(
    self: *StreamJsonAdapter,
    arena: Allocator,
    root: std.json.Value,
    events: *std.ArrayList(wire.Event),
) Allocator.Error!void {
    _ = self;
    const info = wire.json_field(root, "rate_limit_info") orelse root;
    const status_raw = wire.json_str(info, "status");
    const parsed_status = std.meta.stringToEnum(RateLimitStatusWire, status_raw);
    const status: wire.LimitStatus = if (parsed_status) |s| switch (s) {
        .allowed => .allowed,
        .allowed_warning => .allowed_warning,
        .rejected => .rejected,
    } else .other;
    const resets_at = wire.json_i64(info, "resetsAt");
    const direct_msg = wire.json_str(info, "message");
    const limit_type = wire.json_str(info, "rateLimitType");
    const text = if (direct_msg.len > 0)
        try arena.dupe(u8, direct_msg)
    else if (limit_type.len > 0 and status_raw.len > 0)
        try std.fmt.allocPrint(arena, "{s} ({s})", .{ status_raw, limit_type })
    else if (status_raw.len > 0)
        try arena.dupe(u8, status_raw)
    else
        try arena.dupe(u8, "rate_limit");

    try events.append(arena, .{
        .limit = .{
            .text = text,
            .resets_at = resets_at,
            .status = status,
        },
    });
}

fn decode_result(
    self: *StreamJsonAdapter,
    arena: Allocator,
    root: std.json.Value,
    events: *std.ArrayList(wire.Event),
) Allocator.Error!void {
    const cost = wire.json_f64(root, "total_cost_usd");
    const usage_val = wire.json_field(root, "usage");
    const usage = if (usage_val) |u| parse_usage(u, cost) else wire.UsageEvent{ .cost = cost };
    try events.append(arena, .{ .usage = usage });

    var window: u64 = self.context_window;
    if (wire.json_field(root, "modelUsage")) |mu| {
        if (mu == .object) {
            if (self.model.len > 0) {
                if (mu.object.get(self.model)) |entry| {
                    const cw = wire.json_u64(entry, "contextWindow");
                    if (cw > 0) window = cw;
                }
            }
            if (window == self.context_window or window == 0) {
                var it = mu.object.iterator();
                while (it.next()) |kv| {
                    const cw = wire.json_u64(kv.value_ptr.*, "contextWindow");
                    if (cw > 0) {
                        window = cw;
                        break;
                    }
                }
            }
        }
    }
    if (window > 0) self.context_window = window;

    // Last-request context used: input + cache_read + cache_write of the last assistant/message
    // request (spec 3.5 rule 8), falling back to the final entry of `usage.iterations`, then
    // aggregate `result.usage`.
    var used = self.last_req_input + self.last_req_cache_read + self.last_req_cache_write;
    if (used == 0) {
        if (usage_val) |u| {
            if (wire.json_field(u, "iterations")) |iters| {
                if (iters == .array and iters.array.items.len > 0) {
                    const last_it = iters.array.items[iters.array.items.len - 1];
                    used = wire.json_u64(last_it, "input_tokens") +
                        wire.json_u64(last_it, "cache_read_input_tokens") +
                        wire.json_u64(last_it, "cache_creation_input_tokens");
                }
            }
        }
    }
    if (used == 0) {
        used = usage.input + usage.cache_read + usage.cache_write;
    }
    self.last_req_input = 0;
    self.last_req_cache_read = 0;
    self.last_req_cache_write = 0;

    try events.append(arena, .{
        .context = .{
            .used = used,
            .size = window,
        },
    });

    const subtype_str = wire.json_str(root, "subtype");
    const parsed_res = std.meta.stringToEnum(ResultSubtype, subtype_str);
    const is_success = if (parsed_res) |st| st == .success else false;
    const is_error = wire.json_bool(root, "is_error");
    const was_interrupt = self.interrupt_pending;
    self.interrupt_pending = false;
    self.message_open = false;
    self.msg_usage = .{};
    self.msg_has_usage = false;
    self.msg_ttft_ms = null;
    clear_string_map(self.gpa, &self.open_tools);

    if (was_interrupt and !is_success) {
        try events.append(arena, .{
            .turn_end = .{ .stop = .cancelled },
        });
        return;
    }
    if (is_error or !is_success) {
        const res_txt = wire.json_str(root, "result");
        const msg = if (res_txt.len > 0) res_txt else subtype_str;
        try events.append(arena, .{
            .turn_end = .{
                .stop = .@"error",
                .message = try arena.dupe(u8, msg),
            },
        });
        return;
    }
    const stop_reason = map_stop_reason(wire.json_str(root, "stop_reason"));
    try events.append(arena, .{
        .turn_end = .{
            .stop = if (stop_reason == .length) .length else .end_turn,
        },
    });
}

fn record_last_request_usage(self: *StreamJsonAdapter, u: std.json.Value) void {
    const inp = wire.json_u64(u, "input_tokens");
    const cr = wire.json_u64(u, "cache_read_input_tokens");
    const cw = wire.json_u64(u, "cache_creation_input_tokens");
    if (inp + cr + cw > 0) {
        self.last_req_input = inp;
        self.last_req_cache_read = cr;
        self.last_req_cache_write = cw;
    }
}

fn merge_usage(dst: *wire.UsageEvent, src: wire.UsageEvent) void {
    if (src.reported.input) {
        dst.input = src.input;
        dst.reported.input = true;
    }
    if (src.reported.output) {
        dst.output = src.output;
        dst.reported.output = true;
    }
    if (src.reported.cache_read) {
        dst.cache_read = src.cache_read;
        dst.reported.cache_read = true;
    }
    if (src.reported.cache_write) {
        dst.cache_write = src.cache_write;
        dst.cache_write_1h = src.cache_write_1h;
        dst.reported.cache_write = true;
    }
    if (src.reported.thought) {
        dst.thought = src.thought;
        dst.reported.thought = true;
    }
    if (src.cost > 0) dst.cost = src.cost;
}

fn parse_usage(u: std.json.Value, cost: f64) wire.UsageEvent {
    const details = wire.json_field(u, "output_tokens_details");
    const creation = wire.json_field(u, "cache_creation");
    const inp = wire.json_optional_u64(u, "input_tokens");
    const out = wire.json_optional_u64(u, "output_tokens");
    const cr = wire.json_optional_u64(u, "cache_read_input_tokens");
    const cw = wire.json_optional_u64(u, "cache_creation_input_tokens");
    const cw_1h = wire.json_optional_u64(creation, "ephemeral_1h_input_tokens") orelse 0;
    const th = wire.json_optional_u64(details, "thinking_tokens");
    const cache_write = cw orelse 0;
    return .{
        .input = inp orelse 0,
        .output = out orelse 0,
        .cache_read = cr orelse 0,
        .cache_write = cache_write,
        .cache_write_1h = @min(cache_write, cw_1h),
        .thought = th orelse 0,
        .cost = cost,
        .reported = .{
            .input = inp != null,
            .output = out != null,
            .cache_read = cr != null,
            .cache_write = cw != null,
            .thought = th != null,
        },
    };
}

fn map_stop_reason(reason: []const u8) wire.MessageStop {
    const parsed = std.meta.stringToEnum(StopReason, reason) orelse return .other;
    return switch (parsed) {
        .tool_use => .tool_use,
        .max_tokens => .length,
        .end_turn, .stop_sequence => .stop,
    };
}

fn map_tool_name(self: *const StreamJsonAdapter, raw_name: []const u8) []const u8 {
    if (std.mem.eql(u8, raw_name, self.tool_name) or
        std.mem.eql(u8, raw_name, wire.CODEMODE_TOOL))
    {
        return wire.CODEMODE_TOOL;
    }
    return raw_name;
}

fn encode_user_message(arena: Allocator, blocks: []const wire.Block) Allocator.Error![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    try buf.appendSlice(arena, "{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":[");
    for (blocks, 0..) |blk, i| {
        if (i > 0) try buf.append(arena, ',');
        switch (blk) {
            .text => |t| {
                try buf.appendSlice(arena, "{\"type\":\"text\",\"text\":");
                try wire.append_json_string(&buf, arena, t);
                try buf.append(arena, '}');
            },
            .image => |img| {
                try buf.appendSlice(
                    arena,
                    "{\"type\":\"image\",\"source\":{\"type\":\"base64\",\"media_type\":",
                );
                try wire.append_json_string(&buf, arena, img.media_type);
                try buf.appendSlice(arena, ",\"data\":");
                try wire.append_json_string(&buf, arena, img.data);
                try buf.appendSlice(arena, "}}");
            },
        }
    }
    try buf.appendSlice(arena, "]}}");
    return buf.items;
}

fn extract_tool_result_text(arena: Allocator, content: ?std.json.Value) Allocator.Error![]u8 {
    const val = content orelse return arena.dupe(u8, "");
    switch (val) {
        .string => |s| return arena.dupe(u8, s),
        .array => |arr| {
            var out: std.ArrayList(u8) = .empty;
            for (arr.items) |item| {
                const bt_str = wire.json_str(item, "type");
                const btype = std.meta.stringToEnum(ContentBlockType, bt_str) orelse continue;
                if (btype == .text) {
                    const t = wire.json_str(item, "text");
                    if (out.items.len > 0 and t.len > 0) try out.append(arena, '\n');
                    try out.appendSlice(arena, t);
                }
            }
            return out.items;
        },
        else => return arena.dupe(u8, ""),
    }
}

fn set_owned(gpa: Allocator, slot: *[]u8, value: []const u8) Allocator.Error!void {
    const dup = try gpa.dupe(u8, value);
    if (slot.*.len > 0) gpa.free(slot.*);
    slot.* = dup;
}

fn put_owned_map(
    gpa: Allocator,
    map: *std.hash_map.String([]u8),
    key: []const u8,
    value: []const u8,
) Allocator.Error!void {
    if (map.fetchRemove(key)) |old| {
        gpa.free(old.key);
        gpa.free(old.value);
    }
    const k = try gpa.dupe(u8, key);
    errdefer gpa.free(k);
    const v = try gpa.dupe(u8, value);
    errdefer gpa.free(v);
    try map.put(gpa, k, v);
}

fn clear_string_map(gpa: Allocator, map: *std.hash_map.String([]u8)) void {
    var it = map.iterator();
    while (it.next()) |kv| {
        gpa.free(kv.key_ptr.*);
        gpa.free(kv.value_ptr.*);
    }
    map.clearRetainingCapacity();
}

fn free_string_map(gpa: Allocator, map: *std.hash_map.String([]u8)) void {
    clear_string_map(gpa, map);
    map.deinit(gpa);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;
const GOLDEN_CLAUDE_SESSION = @embedFile("testdata/claude-code/session.jsonl");

// reference: src/agent/claude.odin:198
test "wire_stream_json: golden session covers init, stream, tool, perm and result" {
    var adapter = try StreamJsonAdapter.init(testing.allocator, DEFAULT_TOOL_NAME);
    defer adapter.deinit();

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Seed pending set_model so the final recorded `control_response` (`model-1`) resolves cleanly.
    const set_model_out = try adapter.encode(arena, .{ .set_model = .{ .id = "haiku" } });
    try testing.expectEqual(@as(usize, 1), set_model_out.lines.len);
    try testing.expectEqualStrings(
        "{\"type\":\"control_request\",\"request_id\":\"model-1\"," ++
            "\"request\":{\"subtype\":\"set_model\",\"model\":\"haiku\"}}",
        set_model_out.lines[0],
    );
    try testing.expect(adapter.has_pending_set_model());

    var saw_tools_seen = false;
    var saw_ready = false;
    var saw_tool_start = false;
    var saw_permission = false;
    var saw_limit = false;
    var saw_tool_end = false;
    var saw_text_delta = false;
    var saw_context = false;
    var saw_turn_end = false;
    var message_end_count: usize = 0;
    var usage_count: usize = 0;

    var lines = std.mem.splitScalar(u8, GOLDEN_CLAUDE_SESSION, '\n');
    while (lines.next()) |raw_line| {
        const out = try adapter.decode(arena, raw_line);
        for (out.events) |ev| {
            switch (ev) {
                .tools_seen => |ts| {
                    saw_tools_seen = true;
                    try testing.expectEqual(@as(usize, 1), ts.names.len);
                    try testing.expectEqualStrings("mcp__ymir__codemode", ts.names[0]);
                },
                .ready => |r| {
                    saw_ready = true;
                    try testing.expectEqualStrings(
                        "00000000-0000-4000-8000-000000000001",
                        r.session_id,
                    );
                    try testing.expectEqualStrings("claude-haiku-5-5", r.model);
                },
                .tool_start => |ts| {
                    saw_tool_start = true;
                    try testing.expectEqualStrings("toolu_01Fh5r4gm6tqeviz2RqJ7PEk", ts.id);
                    try testing.expectEqualStrings("codemode", ts.name);
                    try testing.expectEqualStrings("{\"code\":\"return 1\"}", ts.args);
                },
                .permission => |perm| {
                    saw_permission = true;
                    try testing.expectEqualStrings("14d0866c-a313-4612-9ad1-ee1ba7db65d9", perm.id);
                    try testing.expectEqualStrings("codemode", perm.tool);
                    try testing.expectEqualStrings("{\"code\":\"return 1\"}", perm.input);
                    // Answer the real permission request and verify `updatedInput` round-trips.
                    const allow_out = try adapter.encode(arena, .{
                        .permission_answer = .{ .id = perm.id, .allow = true },
                    });
                    try testing.expectEqual(@as(usize, 1), allow_out.lines.len);
                    try testing.expectEqualStrings(
                        "{\"type\":\"control_response\",\"response\":" ++
                            "{\"subtype\":\"success\"," ++
                            "\"request_id\":\"14d0866c-a313-4612-9ad1-ee1ba7db65d9\"," ++
                            "\"response\":{\"behavior\":\"allow\"," ++
                            "\"updatedInput\":{\"code\":\"return 1\"}}}}",
                        allow_out.lines[0],
                    );
                },
                .limit => |lim| {
                    saw_limit = true;
                    try testing.expectEqual(wire.LimitStatus.allowed, lim.status);
                    try testing.expectEqual(@as(i64, 1796118000), lim.resets_at);
                },
                .tool_end => |te| {
                    saw_tool_end = true;
                    try testing.expectEqualStrings("toolu_01Fh5r4gm6tqeviz2RqJ7PEk", te.id);
                    try testing.expectEqualStrings("probe_ok", te.text);
                    try testing.expect(!te.is_error);
                },
                .text_delta => |td| {
                    saw_text_delta = true;
                    try testing.expectEqualStrings("OK", td);
                },
                .message_end => |me| {
                    message_end_count += 1;
                    if (message_end_count == 1) {
                        try testing.expectEqual(wire.MessageStop.tool_use, me.stop);
                    } else {
                        try testing.expectEqual(wire.MessageStop.stop, me.stop);
                    }
                },
                .usage => {
                    usage_count += 1;
                },
                .context => |ctx| {
                    saw_context = true;
                    // Last assistant request: 2 input + 1457 cache_read + 0 cache_write = 1459.
                    try testing.expectEqual(@as(u64, 1459), ctx.used);
                    try testing.expectEqual(@as(u64, 1_000_000), ctx.size);
                },
                .turn_end => |te| {
                    saw_turn_end = true;
                    try testing.expectEqual(wire.TurnStop.end_turn, te.stop);
                    try testing.expectEqualStrings("", te.message);
                },
                else => {},
            }
        }
    }

    try testing.expect(saw_tools_seen);
    try testing.expect(saw_ready);
    try testing.expect(saw_tool_start);
    try testing.expect(saw_permission);
    try testing.expect(saw_limit);
    try testing.expect(saw_tool_end);
    try testing.expect(saw_text_delta);
    try testing.expect(saw_context);
    try testing.expect(saw_turn_end);
    try testing.expectEqual(@as(usize, 2), message_end_count);
    try testing.expectEqual(@as(usize, 3), usage_count);
    try testing.expect(!adapter.has_pending_set_model());
    try testing.expectEqualStrings("claude-haiku-5-5", adapter.current_model());
}

// reference: src/agent/claude.odin:334
test "wire_stream_json: encode prompt image, steer, cancel, set_level and deny" {
    var adapter = try StreamJsonAdapter.init(testing.allocator, DEFAULT_TOOL_NAME);
    defer adapter.deinit();

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const prompt_out = try adapter.encode(arena, .{
        .prompt = .{
            .blocks = &.{
                .{ .text = "inspect this" },
                .{ .image = .{ .media_type = "image/png", .data = "iVBORw==" } },
            },
        },
    });
    try testing.expectEqual(@as(usize, 1), prompt_out.lines.len);
    try testing.expectEqualStrings(
        "{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":[" ++
            "{\"type\":\"text\",\"text\":\"inspect this\"}," ++
            "{\"type\":\"image\",\"source\":{\"type\":\"base64\"," ++
            "\"media_type\":\"image/png\",\"data\":\"iVBORw==\"}}]}}",
        prompt_out.lines[0],
    );

    const steer_out = try adapter.encode(arena, .{
        .steer = .{ .blocks = &.{.{ .text = "stop there" }} },
    });
    try testing.expectEqual(@as(usize, 1), steer_out.lines.len);
    try testing.expectEqualStrings(
        "{\"type\":\"user\",\"message\":{\"role\":\"user\"," ++
            "\"content\":[{\"type\":\"text\",\"text\":\"stop there\"}]}}",
        steer_out.lines[0],
    );

    const cancel_out = try adapter.encode(arena, .cancel);
    try testing.expectEqual(@as(usize, 1), cancel_out.lines.len);
    try testing.expectEqualStrings(
        "{\"type\":\"control_request\",\"request_id\":\"abort-1\"," ++
            "\"request\":{\"subtype\":\"interrupt\"}}",
        cancel_out.lines[0],
    );

    const level_out = try adapter.encode(arena, .{ .set_level = .{ .level = "high" } });
    try testing.expectEqual(@as(usize, 0), level_out.lines.len);
    try testing.expectEqual(@as(usize, 1), level_out.events.len);
    try testing.expect(level_out.events[0] == .restart_needed);

    const deny_out = try adapter.encode(arena, .{
        .permission_answer = .{ .id = "req-9", .allow = false, .message = "only codemode" },
    });
    try testing.expectEqual(@as(usize, 1), deny_out.lines.len);
    try testing.expectEqualStrings(
        "{\"type\":\"control_response\",\"response\":{\"subtype\":\"success\"," ++
            "\"request_id\":\"req-9\"," ++
            "\"response\":{\"behavior\":\"deny\",\"message\":\"only codemode\"}}}",
        deny_out.lines[0],
    );
}

// no reference test: synthetic edge-case lines for P8 stream-json adapter
test "wire_stream_json: synthetic MCP error, thinking, interrupt, subagent and error" {
    var adapter = try StreamJsonAdapter.init(testing.allocator, DEFAULT_TOOL_NAME);
    defer adapter.deinit();

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Synthetic: system/init where ymir MCP server failed to connect -> fatal error.
    const bad_init = try adapter.decode(
        arena,
        "{\"type\":\"system\",\"subtype\":\"init\",\"session_id\":\"s1\"," ++
            "\"model\":\"haiku\",\"tools\":[]," ++
            "\"mcp_servers\":[{\"name\":\"ymir\",\"status\":\"failed\"}]}",
    );
    try testing.expectEqual(@as(usize, 2), bad_init.events.len);
    try testing.expect(bad_init.events[0] == .tools_seen);
    try testing.expect(bad_init.events[1] == .err);
    try testing.expectEqual(wire.ErrorClass.fatal, bad_init.events[1].err.class);
    try testing.expectEqualStrings(MCP_CONNECT_ERROR, bad_init.events[1].err.message);

    // Synthetic: subagent line with non-empty parent_tool_use_id is ignored.
    const sub = try adapter.decode(
        arena,
        "{\"type\":\"stream_event\",\"parent_tool_use_id\":\"toolu_parent\"," ++
            "\"event\":{\"type\":\"content_block_delta\"," ++
            "\"delta\":{\"type\":\"text_delta\",\"text\":\"hidden\"}}}",
    );
    try testing.expectEqual(@as(usize, 0), sub.events.len);

    // Synthetic: thinking_delta.
    const think = try adapter.decode(
        arena,
        "{\"type\":\"stream_event\",\"parent_tool_use_id\":null," ++
            "\"event\":{\"type\":\"content_block_delta\"," ++
            "\"delta\":{\"type\":\"thinking_delta\",\"thinking\":\"plan\"}}}",
    );
    try testing.expectEqual(@as(usize, 1), think.events.len);
    try testing.expectEqualStrings("plan", think.events[0].thinking_delta);

    // Synthetic: cancel followed by non-success result -> turn_end.cancelled.
    _ = try adapter.encode(arena, .cancel);
    const cancelled = try adapter.decode(
        arena,
        "{\"type\":\"result\",\"subtype\":\"error_during_execution\"," ++
            "\"is_error\":true,\"result\":\"interrupted\"," ++
            "\"usage\":{\"input_tokens\":10,\"output_tokens\":2}}",
    );
    try testing.expectEqual(@as(usize, 3), cancelled.events.len);
    try testing.expectEqual(wire.TurnStop.cancelled, cancelled.events[2].turn_end.stop);

    // Synthetic: non-cancelled error result -> turn_end.error.
    const failed = try adapter.decode(
        arena,
        "{\"type\":\"result\",\"subtype\":\"error_during_execution\"," ++
            "\"is_error\":true,\"result\":\"overloaded\"," ++
            "\"usage\":{\"input_tokens\":1,\"output_tokens\":0}}",
    );
    try testing.expectEqual(wire.TurnStop.@"error", failed.events[2].turn_end.stop);
    try testing.expectEqualStrings("overloaded", failed.events[2].turn_end.message);

    // Synthetic: set_model control_response error -> turn error.
    _ = try adapter.encode(arena, .{ .set_model = .{ .id = "bad-model" } });
    const bad_model = try adapter.decode(
        arena,
        "{\"type\":\"control_response\",\"response\":{\"subtype\":\"error\"," ++
            "\"request_id\":\"model-2\",\"error\":\"unknown model\"}}",
    );
    try testing.expectEqual(@as(usize, 1), bad_model.events.len);
    try testing.expectEqual(wire.ErrorClass.turn, bad_model.events[0].err.class);
    try testing.expectEqualStrings("unknown model", bad_model.events[0].err.message);

    // Synthetic: string tool_result with is_error=true.
    const err_res = try adapter.decode(
        arena,
        "{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":[" ++
            "{\"type\":\"tool_result\",\"tool_use_id\":\"t1\"," ++
            "\"is_error\":true,\"content\":\"boom\"}]}}",
    );
    try testing.expectEqual(@as(usize, 1), err_res.events.len);
    try testing.expectEqualStrings("t1", err_res.events[0].tool_end.id);
    try testing.expectEqualStrings("boom", err_res.events[0].tool_end.text);
    try testing.expect(err_res.events[0].tool_end.is_error);

    // stderr_line produces no events.
    const err_evs = try adapter.stderr_line(arena, "some warning");
    try testing.expectEqual(@as(usize, 0), err_evs.len);
}

test "wire_stream_json: maps bare codemode tool name alongside prefixed MCP name" {
    var adapter = try StreamJsonAdapter.init(testing.allocator, DEFAULT_TOOL_NAME);
    defer adapter.deinit();

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const out = try adapter.decode(
        arena,
        "{\"type\":\"assistant\",\"message\":{\"model\":\"claude-opus-5-5\"," ++
            "\"content\":[{\"type\":\"tool_use\",\"id\":\"tu-bare-1\"," ++
            "\"name\":\"codemode\",\"input\":{\"code\":\"return 1\"}}]}}",
    );
    try testing.expectEqual(@as(usize, 1), out.events.len);
    try testing.expectEqualStrings("tu-bare-1", out.events[0].tool_start.id);
    try testing.expectEqualStrings(wire.CODEMODE_TOOL, out.events[0].tool_start.name);
}

test "wire_stream_json: tool_result with image blocks preserves text cleanly" {
    var adapter = try StreamJsonAdapter.init(testing.allocator, DEFAULT_TOOL_NAME);
    defer adapter.deinit();

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const out = try adapter.decode(
        arena,
        "{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":[{" ++
            "\"type\":\"tool_result\",\"tool_use_id\":\"tu-img-1\",\"content\":[" ++
            "{\"type\":\"text\",\"text\":\"Attached images (in order): [1] REF\"}," ++
            "{\"type\":\"image\",\"source\":{\"type\":\"base64\",\"media_type\":\"image/png\",\"data\":\"iVBORw==\"}}" ++
            "]}]}}",
    );
    try testing.expectEqual(@as(usize, 1), out.events.len);
    try testing.expectEqualStrings("tu-img-1", out.events[0].tool_end.id);
    try testing.expectEqualStrings("Attached images (in order): [1] REF", out.events[0].tool_end.text);
    try testing.expect(!out.events[0].tool_end.is_error);
}
