//! Layer 3 pure wire adapter for Antigravity (`agy acp` JSON-RPC 2.0 on stdio).
//! No I/O happens here: `encode`, `decode`, and `stderr_line` maintain small per-session state
//! (pending JSON-RPC call ids, discovered `level_config` id, open permission requests, and open
//! tool call ids) and emit normalized `wire.Event`s and reply lines.

const AcpAdapter = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const wire = @import("wire.zig");
const descriptor = @import("descriptor.zig");
const public_usage = @import("../providers/public_usage.zig");

pub const DEFAULT_TOOL_NAME = "mcp_ymir_codemode";
pub const DEFAULT_LOGIN_HINT = "run `agy` once and sign in with Google";
pub const SUBSCRIPTION_ERROR = "this Google account has no plan that includes Antigravity";
pub const REFUSAL_ERROR = "Antigravity: the model refused this request.";
pub const STDERR_AUTH_PREFIX = "Open the following link to authenticate the ACP server: ";
pub const PREFERRED_AUTH_METHOD = "oauth-personal";
/// Maximum time (ms) a turn waits for an in-browser ACP `authenticate` sign-in.
pub const AUTH_WAIT_MS: u64 = 5 * 60_000;
/// Maximum bytes kept for a single `session/update` text or tool result payload.
pub const SESSION_UPDATE_TEXT_MAX_BYTES: usize = 256 * 1024;

pub const CONVERSATION_LOST_ERROR =
    "Antigravity: conversation not found; a new conversation starts.";
pub const INLINE_MEDIA_BUDGET_ERROR =
    "Antigravity: conversation exceeded the 24 MiB inline media limit; " ++
    "a fresh conversation starts.";
pub const STREAM_IDLE_STALL_WARN_THRESHOLD: u32 = 1;
pub const STREAM_IDLE_STALL_ROLLOVER_THRESHOLD: u32 = 2;
pub const STREAM_IDLE_MEDIA_WARN_ERROR =
    "Antigravity: STREAM_IDLE_TIMEOUT with accumulated inline media; " ++
    "consider a fresh conversation if stalls persist.";
pub const STREAM_IDLE_MEDIA_ROLLOVER_ERROR =
    "Antigravity: repeated STREAM_IDLE_TIMEOUT stalls with accumulated inline media; " ++
    "a fresh conversation starts.";

const AUTH_REQUIRED_CODE: i64 = -32000;
const RESOURCE_NOT_FOUND_CODE: i64 = -32002;
const METHOD_NOT_FOUND_CODE: i64 = -32601;
const AUTH_METHODS_MAX: usize = 32;
const AUTH_ATTEMPTS_MAX: u32 = 1;

/// Closed set of ACP `authMethods[].type` kinds that run inside the agent process.
const AuthMethodType = enum {
    agent,
};

/// Closed set of outbound JSON-RPC call kinds tracked by numeric `id`.
const PendingCall = enum {
    initialize,
    authenticate,
    session_new,
    session_resume,
    prompt,
    steer_prompt,
    set_model,
    set_level,
};

/// Closed set of incoming JSON-RPC methods from the ACP server.
const IncomingMethod = enum {
    @"session/request_permission",
    @"session/update",
};

/// Closed set of `sessionUpdate` discriminators inside `session/update`.
const SessionUpdateKind = enum {
    agent_message_chunk,
    agent_thought_chunk,
    tool_call,
    tool_call_update,
    usage_update,
    available_commands_update,
    config_option_update,
    session_info_update,
};

const ToolStatus = enum {
    pending,
    in_progress,
    completed,
    failed,
};

const ToolContentType = enum {
    content,
    diff,
};

const InnerContentType = enum {
    text,
};

const ConfigOptionId = enum {
    model,
    thought_level,
    thinking_level,
};

const PermissionOptionKindWire = enum {
    allow_once,
    allow_always,
    reject_once,
    reject_always,
};

const StopReasonWire = enum {
    end_turn,
    cancelled,
    max_tokens,
    max_turn_requests,
    refusal,
};

const PendingAsk = struct {
    /// Exact JSON token for the incoming request id (e.g. `"1"` or `7`).
    raw_rpc_id: []u8,
    allow_always: []u8,
    allow_once: []u8,
    reject_once: []u8,
    reject_always: []u8,
    first_option: []u8,

    fn deinit(self: *PendingAsk, gpa: Allocator) void {
        gpa.free(self.raw_rpc_id);
        if (self.allow_always.len > 0) gpa.free(self.allow_always);
        if (self.allow_once.len > 0) gpa.free(self.allow_once);
        if (self.reject_once.len > 0) gpa.free(self.reject_once);
        if (self.reject_always.len > 0) gpa.free(self.reject_always);
        if (self.first_option.len > 0) gpa.free(self.first_option);
    }
};

const OpenTool = struct {
    name: []u8,
    ended: bool = false,
};

const SavedModel = struct {
    id: []u8,
    name: []u8,
};

gpa: Allocator,
tool_name: []u8,
login_hint: []u8,
cwd: []u8 = &.{},
session_id: []u8 = &.{},
desired_model: []u8 = &.{},
desired_level: []u8 = &.{},
current_model: []u8 = &.{},
current_level: []u8 = &.{},
/// Discovered from `session/new` `configOptions`
/// (`thought_level` on 1.5, `thinking_level` on 1.4.1).
level_config: []u8 = &.{},
rules_block: []u8 = &.{},
supports_system_prompt_append: bool = false,
supports_mid_turn_steer: bool = false,
supports_session_resume: bool = false,
supports_eager_mcp_servers: bool = false,
cancel_in_flight: bool = false,
resume_session_id: []u8 = &.{},
inline_media_bytes: usize = 0,
stream_idle_stalls: u32 = 0,
initialized: bool = false,
next_id: u64 = 0,
pending_config: u32 = 0,
ready_deferred: bool = false,
auth_attempts: u32 = 0,
auth_in_flight: bool = false,
auth_methods: std.ArrayList([]u8) = .empty,
saved_models: std.ArrayList(SavedModel) = .empty,
saved_levels: std.ArrayList([]u8) = .empty,
pending_calls: std.hash_map.Auto(u64, PendingCall) = .empty,
pending_asks: std.hash_map.String(PendingAsk) = .empty,
open_tools: std.hash_map.String(OpenTool) = .empty,

pub fn init(
    gpa: Allocator,
    tool_name: []const u8,
    login_hint: []const u8,
) Allocator.Error!AcpAdapter {
    const tname = if (tool_name.len > 0) tool_name else DEFAULT_TOOL_NAME;
    const hint = if (login_hint.len > 0) login_hint else DEFAULT_LOGIN_HINT;
    const owned_tool = try gpa.dupe(u8, tname);
    errdefer gpa.free(owned_tool);
    const owned_hint = try gpa.dupe(u8, hint);
    return .{
        .gpa = gpa,
        .tool_name = owned_tool,
        .login_hint = owned_hint,
    };
}

pub fn deinit(self: *AcpAdapter) void {
    self.gpa.free(self.tool_name);
    self.gpa.free(self.login_hint);
    free_slice(self.gpa, &self.cwd);
    free_slice(self.gpa, &self.session_id);
    free_slice(self.gpa, &self.desired_model);
    free_slice(self.gpa, &self.desired_level);
    free_slice(self.gpa, &self.current_model);
    free_slice(self.gpa, &self.current_level);
    free_slice(self.gpa, &self.level_config);
    free_slice(self.gpa, &self.rules_block);
    free_slice(self.gpa, &self.resume_session_id);
    self.clear_auth_methods();
    self.auth_methods.deinit(self.gpa);
    self.clear_saved_options();
    self.saved_models.deinit(self.gpa);
    self.saved_levels.deinit(self.gpa);
    self.pending_calls.deinit(self.gpa);
    self.clear_asks();
    self.pending_asks.deinit(self.gpa);
    self.clear_tools();
    self.open_tools.deinit(self.gpa);
    self.* = undefined;
}

pub fn current_session_id(self: *const AcpAdapter) []const u8 {
    return self.session_id;
}

pub fn discovered_level_config(self: *const AcpAdapter) []const u8 {
    return self.level_config;
}
pub fn supports_resume(self: *const AcpAdapter) bool {
    return self.supports_session_resume;
}

pub fn accumulated_inline_media_bytes(self: *const AcpAdapter) usize {
    return self.inline_media_bytes;
}

pub fn stream_idle_stall_count(self: *const AcpAdapter) u32 {
    return self.stream_idle_stalls;
}

/// Pure encoder: turns one normalized command into outbound ACP JSON-RPC lines.
pub fn encode(
    self: *AcpAdapter,
    arena: Allocator,
    cmd: wire.Command,
) Allocator.Error!wire.Output {
    var lines: std.ArrayList([]const u8) = .empty;

    switch (cmd) {
        .start => |start| {
            try set_owned(self.gpa, &self.cwd, start.cwd);
            try set_owned(self.gpa, &self.desired_model, start.model);
            try set_owned(self.gpa, &self.desired_level, start.level);
            try set_owned(self.gpa, &self.rules_block, start.rules_block);
            try set_owned(self.gpa, &self.resume_session_id, start.@"resume");

            if (!self.initialized) {
                const client_name = if (start.client_name.len > 0) start.client_name else "ymir";
                const client_ver = if (start.client_version.len > 0)
                    start.client_version
                else
                    "0.1.0";
                var params: std.ArrayList(u8) = .empty;
                try params.appendSlice(
                    arena,
                    "{\"protocolVersion\":1,\"clientCapabilities\":" ++
                        "{\"fs\":{\"readTextFile\":false,\"writeTextFile\":false}," ++
                        "\"terminal\":false},\"clientInfo\":{\"name\":",
                );
                try wire.append_json_string(&params, arena, client_name);
                try params.appendSlice(arena, ",\"version\":");
                try wire.append_json_string(&params, arena, client_ver);
                try params.appendSlice(arena, "}}");
                try self.append_call(arena, &lines, .initialize, "initialize", params.items);
            } else {
                // Already initialized (e.g. L5 fold opening a fresh session on the same child).
                free_slice(self.gpa, &self.session_id);
                self.inline_media_bytes = 0;
                self.stream_idle_stalls = 0;
                self.clear_tools();
                self.auth_attempts = 0;
                self.auth_in_flight = false;
                try self.append_session_start(arena, &lines);
            }
        },
        .prompt => |prompt| {
            try self.append_prompt_call(arena, &lines, .prompt, prompt);
        },
        .steer => |prompt| {
            if (self.supports_mid_turn_steer and self.session_id.len > 0) {
                try self.append_prompt_call(arena, &lines, .steer_prompt, prompt);
            }
        },
        .cancel => {
            if (self.session_id.len > 0 and !self.cancel_in_flight) {
                var buf: std.ArrayList(u8) = .empty;
                try buf.appendSlice(
                    arena,
                    "{\"jsonrpc\":\"2.0\",\"method\":\"session/cancel\",\"params\":{\"sessionId\":",
                );
                try wire.append_json_string(&buf, arena, self.session_id);
                try buf.appendSlice(arena, "}}");
                try lines.append(arena, buf.items);
                if (self.has_pending_prompt()) self.cancel_in_flight = true;
            }
            // Cancel any open permission requests so the child does not stall waiting on them.
            var it = self.pending_asks.iterator();
            while (it.next()) |kv| {
                try lines.append(
                    arena,
                    try format_permission_reply(arena, kv.value_ptr.raw_rpc_id, ""),
                );
            }
            self.clear_asks();
        },
        .set_model => |sm| {
            try set_owned(self.gpa, &self.desired_model, sm.id);
            if (self.session_id.len > 0 and
                sm.id.len > 0 and
                !std.mem.eql(u8, sm.id, self.current_model))
            {
                try self.append_set_config(arena, &lines, .set_model, "model", sm.id);
            }
        },
        .set_level => |sl| {
            try set_owned(self.gpa, &self.desired_level, sl.level);
            if (self.session_id.len > 0 and
                self.level_config.len > 0 and
                sl.level.len > 0 and
                !std.mem.eql(u8, sl.level, self.current_level))
            {
                try self.append_set_config(arena, &lines, .set_level, self.level_config, sl.level);
            }
        },
        .permission_answer => |ans| {
            if (self.pending_asks.fetchRemove(ans.id)) |kv| {
                var ask = kv.value;
                defer self.gpa.free(kv.key);
                defer ask.deinit(self.gpa);

                const chosen: []const u8 = if (ans.allow)
                    if (ask.allow_always.len > 0)
                        ask.allow_always
                    else if (ask.allow_once.len > 0)
                        ask.allow_once
                    else
                        ask.first_option
                else if (ask.reject_once.len > 0)
                    ask.reject_once
                else
                    ask.reject_always;

                try lines.append(
                    arena,
                    try format_permission_reply(arena, ask.raw_rpc_id, chosen),
                );
            }
        },
        .close => {
            self.initialized = false;
            self.pending_config = 0;
            self.ready_deferred = false;
            self.auth_attempts = 0;
            self.auth_in_flight = false;
            self.clear_auth_methods();
            free_slice(self.gpa, &self.session_id);
            free_slice(self.gpa, &self.rules_block);
            self.supports_system_prompt_append = false;
            self.supports_mid_turn_steer = false;
            self.supports_session_resume = false;
            self.supports_eager_mcp_servers = false;
            self.cancel_in_flight = false;
            free_slice(self.gpa, &self.resume_session_id);
            self.inline_media_bytes = 0;
            self.stream_idle_stalls = 0;
            self.pending_calls.clearRetainingCapacity();
            self.clear_asks();
            self.clear_tools();
        },
    }

    return .{
        .lines = lines.items,
        .events = &.{},
    };
}

/// Pure decoder: parses one stdout JSON-RPC line into normalized events and reply lines.
pub fn decode(
    self: *AcpAdapter,
    arena: Allocator,
    line: []const u8,
) Allocator.Error!wire.Output {
    const trimmed = std.mem.trim(u8, line, " \t\r\n");
    if (trimmed.len == 0) return .{};

    var parsed = std.json.parseFromSlice(std.json.Value, arena, trimmed, .{}) catch return .{};
    defer parsed.deinit();
    const root = parsed.value;
    if (root != .object) return .{};

    var events: std.ArrayList(wire.Event) = .empty;
    var replies: std.ArrayList([]const u8) = .empty;

    const method_str = wire.json_str(root, "method");
    if (method_str.len > 0) {
        if (wire.json_field(root, "id")) |id_val| {
            try self.decode_request(arena, root, method_str, id_val, &events, &replies);
        } else if (std.meta.stringToEnum(IncomingMethod, method_str)) |m| {
            if (m == .@"session/update") {
                const params = wire.json_field(root, "params");
                if (wire.json_field(params, "update")) |upd| {
                    try self.decode_update(arena, upd, &events);
                }
            }
        }
        return .{ .lines = replies.items, .events = events.items };
    }

    // Response to an outbound call we initiated.
    const id_val = wire.json_field(root, "id") orelse return .{};
    const call_id: u64 = switch (id_val) {
        .integer => |n| if (n >= 0) @intCast(n) else return .{},
        else => return .{},
    };
    const kv = self.pending_calls.fetchRemove(call_id) orelse return .{};
    const kind = kv.value;

    if (wire.json_field(root, "error")) |err_val| {
        try self.decode_error_response(arena, kind, err_val, &events, &replies);
        return .{ .lines = replies.items, .events = events.items };
    }

    const res = wire.json_field(root, "result") orelse return .{};
    switch (kind) {
        .initialize => {
            self.initialized = true;
            self.auth_attempts = 0;
            self.auth_in_flight = false;
            self.apply_initialize_capabilities(res);
            try self.apply_auth_methods(res);
            try self.append_session_start(arena, &replies);
        },
        .authenticate => {
            self.auth_in_flight = false;
            try self.append_session_start(arena, &replies);
        },
        .session_new, .session_resume => {
            self.auth_attempts = 0;
            self.auth_in_flight = false;
            self.cancel_in_flight = false;
            try self.decode_session_new_result(arena, res, &events, &replies);
            free_slice(self.gpa, &self.resume_session_id);
        },
        .set_model, .set_level => {
            try self.apply_config_options(res);
            if (self.pending_config > 0) self.pending_config -= 1;
            if (self.ready_deferred and self.pending_config == 0) {
                self.ready_deferred = false;
                try self.emit_ready(arena, &events);
            }
        },
        .prompt, .steer_prompt => {
            self.stream_idle_stalls = 0;
            try self.decode_prompt_usage(arena, res, &events);
            if (!self.has_pending_prompt()) {
                self.cancel_in_flight = false;
                try self.decode_prompt_stop(arena, res, &events);
            }
        },
    }

    return .{ .lines = replies.items, .events = events.items };
}

/// Pure stderr handler: extracts the Google sign-in URL emitted by ACP servers on stderr.
pub fn stderr_line(
    self: *AcpAdapter,
    arena: Allocator,
    text: []const u8,
) Allocator.Error![]const wire.Event {
    const idx = std.mem.indexOf(u8, text, STDERR_AUTH_PREFIX) orelse return &.{};
    const url = std.mem.trim(u8, text[idx + STDERR_AUTH_PREFIX.len ..], " \t\r\n");
    if (url.len == 0) return &.{};

    const events = try arena.alloc(wire.Event, 1);
    events[0] = .{
        .auth_required = .{
            .url = try arena.dupe(u8, url),
            .hint = try arena.dupe(u8, self.login_hint),
            .waiting = true,
        },
    };
    return events;
}

fn decode_request(
    self: *AcpAdapter,
    arena: Allocator,
    root: std.json.Value,
    method_str: []const u8,
    id_val: std.json.Value,
    events: *std.ArrayList(wire.Event),
    replies: *std.ArrayList([]const u8),
) Allocator.Error!void {
    const raw_rpc_id = try wire.stringify_json_value(arena, id_val);
    const known = std.meta.stringToEnum(IncomingMethod, method_str);
    if (known == null or known.? != .@"session/request_permission") {
        // Reject fs/*, terminal/*, and any other client method with -32601.
        var buf: std.ArrayList(u8) = .empty;
        try buf.appendSlice(arena, "{\"jsonrpc\":\"2.0\",\"id\":");
        try buf.appendSlice(arena, raw_rpc_id);
        try buf.appendSlice(
            arena,
            ",\"error\":{\"code\":-32601,\"message\":\"Method not found\"}}",
        );
        try replies.append(arena, buf.items);
        return;
    }

    const params = wire.json_field(root, "params");
    const tc = wire.json_field(params, "toolCall");
    const raw_name = wire.json_str(tc, "name");
    const raw_title = wire.json_str(tc, "title");
    const mapped_tool = self.map_tool_name(raw_name, raw_title);
    const input_json = try extract_tool_args_json(arena, tc);

    var allow_always: []const u8 = "";
    var allow_once: []const u8 = "";
    var reject_once: []const u8 = "";
    var reject_always: []const u8 = "";
    var first_option: []const u8 = "";

    var norm_opts: std.ArrayList(wire.PermissionOption) = .empty;
    if (wire.json_field(params, "options")) |opts_val| {
        if (opts_val == .array) {
            for (opts_val.array.items) |opt| {
                const oid = wire.json_str(opt, "optionId");
                if (oid.len == 0) continue;
                if (first_option.len == 0) first_option = oid;
                const kind: wire.PermissionOptionKind = if (std.meta.stringToEnum(
                    PermissionOptionKindWire,
                    wire.json_str(opt, "kind"),
                )) |k| switch (k) {
                    .allow_once => blk: {
                        allow_once = oid;
                        break :blk .allow_once;
                    },
                    .allow_always => blk: {
                        allow_always = oid;
                        break :blk .allow_always;
                    },
                    .reject_once => blk: {
                        reject_once = oid;
                        break :blk .reject_once;
                    },
                    .reject_always => blk: {
                        reject_always = oid;
                        break :blk .reject_always;
                    },
                } else .other;
                try norm_opts.append(arena, .{
                    .id = try arena.dupe(u8, oid),
                    .kind = kind,
                });
            }
        }
    }

    const ask_id = switch (id_val) {
        .string => |s| try arena.dupe(u8, s),
        else => raw_rpc_id,
    };
    try self.put_ask(ask_id, .{
        .raw_rpc_id = try self.gpa.dupe(u8, raw_rpc_id),
        .allow_always = try dupe_optional(self.gpa, allow_always),
        .allow_once = try dupe_optional(self.gpa, allow_once),
        .reject_once = try dupe_optional(self.gpa, reject_once),
        .reject_always = try dupe_optional(self.gpa, reject_always),
        .first_option = try dupe_optional(self.gpa, first_option),
    });

    try events.append(arena, .{
        .permission = .{
            .id = ask_id,
            .tool = try arena.dupe(u8, mapped_tool),
            .input = input_json,
            .options = norm_opts.items,
        },
    });
}

fn decode_update(
    self: *AcpAdapter,
    arena: Allocator,
    upd: std.json.Value,
    events: *std.ArrayList(wire.Event),
) Allocator.Error!void {
    const kind_str = wire.json_str(upd, "sessionUpdate");
    const kind = std.meta.stringToEnum(SessionUpdateKind, kind_str) orelse return;
    switch (kind) {
        .agent_message_chunk => {
            const content = wire.json_field(upd, "content") orelse return;
            const ct_str = wire.json_str(content, "type");
            const ctype = std.meta.stringToEnum(InnerContentType, ct_str) orelse return;
            if (ctype != .text) return;
            const txt = cap_utf8_bytes(
                wire.json_str(content, "text"),
                SESSION_UPDATE_TEXT_MAX_BYTES,
            );
            if (txt.len > 0) {
                try events.append(arena, .{ .text_delta = try arena.dupe(u8, txt) });
            }
        },
        .agent_thought_chunk => {
            const content = wire.json_field(upd, "content") orelse return;
            const ct_str = wire.json_str(content, "type");
            const ctype = std.meta.stringToEnum(InnerContentType, ct_str) orelse return;
            if (ctype != .text) return;
            const txt = cap_utf8_bytes(
                wire.json_str(content, "text"),
                SESSION_UPDATE_TEXT_MAX_BYTES,
            );
            if (txt.len > 0) {
                try events.append(arena, .{ .thinking_delta = try arena.dupe(u8, txt) });
            }
        },
        .tool_call, .tool_call_update => {
            const call_id = wire.json_str(upd, "toolCallId");
            if (call_id.len == 0) return;

            const raw_name = wire.json_str(upd, "name");
            const raw_title = wire.json_str(upd, "title");
            // A `tool_call` opens a tool even with no name and no title: such a tool maps to
            // `tool`, which is not codemode, so the session stops the child.
            const opens = kind == .tool_call or raw_name.len > 0 or raw_title.len > 0;
            if (!self.open_tools.contains(call_id) and opens) {
                const mapped = self.map_tool_name(raw_name, raw_title);
                const args = try extract_tool_args_json(arena, upd);
                const key = try self.gpa.dupe(u8, call_id);
                errdefer self.gpa.free(key);
                const val_name = try self.gpa.dupe(u8, mapped);
                errdefer self.gpa.free(val_name);
                try self.open_tools.put(self.gpa, key, .{ .name = val_name, .ended = false });
                try events.append(arena, .{
                    .tool_start = .{
                        .id = try arena.dupe(u8, call_id),
                        .name = try arena.dupe(u8, mapped),
                        .args = args,
                    },
                });
            }

            const st_str = wire.json_str(upd, "status");
            const status = std.meta.stringToEnum(ToolStatus, st_str) orelse return;
            switch (status) {
                .completed, .failed => {
                    if (self.open_tools.getPtr(call_id)) |entry| {
                        if (!entry.ended) {
                            entry.ended = true;
                            const txt = try extract_acp_tool_result(arena, upd);
                            try events.append(arena, .{
                                .tool_end = .{
                                    .id = try arena.dupe(u8, call_id),
                                    .text = txt,
                                    .is_error = (status == .failed),
                                },
                            });
                        }
                    }
                },
                .pending, .in_progress => {},
            }
        },
        .usage_update => {
            try events.append(arena, .{
                .context = .{
                    .used = wire.json_u64(upd, "used"),
                    .size = wire.json_u64(upd, "size"),
                },
            });
        },
        .config_option_update => try self.apply_config_options(upd),
        .available_commands_update, .session_info_update => {},
    }
}

fn decode_session_new_result(
    self: *AcpAdapter,
    arena: Allocator,
    res: std.json.Value,
    events: *std.ArrayList(wire.Event),
    replies: *std.ArrayList([]const u8),
) Allocator.Error!void {
    const sid = wire.json_str(res, "sessionId");
    const effective_sid = if (sid.len > 0) sid else self.resume_session_id;
    try set_owned(self.gpa, &self.session_id, effective_sid);
    try self.apply_config_options(res);

    self.pending_config = 0;
    if (self.desired_model.len > 0 and !std.mem.eql(u8, self.desired_model, self.current_model)) {
        try self.append_set_config(arena, replies, .set_model, "model", self.desired_model);
        self.pending_config += 1;
    }
    if (self.desired_level.len > 0 and
        self.level_config.len > 0 and
        !std.mem.eql(u8, self.desired_level, self.current_level))
    {
        try self.append_set_config(
            arena,
            replies,
            .set_level,
            self.level_config,
            self.desired_level,
        );
        self.pending_config += 1;
    }

    if (self.pending_config > 0) {
        self.ready_deferred = true;
    } else {
        self.ready_deferred = false;
        try self.emit_ready(arena, events);
    }
}

fn apply_config_options(self: *AcpAdapter, res: std.json.Value) Allocator.Error!void {
    const opts_val = wire.json_field(res, "configOptions") orelse return;
    if (opts_val != .array) return;

    for (opts_val.array.items) |opt| {
        const id_str = wire.json_str(opt, "id");
        const cid = std.meta.stringToEnum(ConfigOptionId, id_str) orelse continue;
        const cur = wire.json_str(opt, "currentValue");
        switch (cid) {
            .model => {
                if (cur.len > 0) try set_owned(self.gpa, &self.current_model, cur);
                if (wire.json_field(opt, "options")) |vals| {
                    if (vals == .array) {
                        for (self.saved_models.items) |m| {
                            self.gpa.free(m.id);
                            self.gpa.free(m.name);
                        }
                        self.saved_models.clearRetainingCapacity();
                        for (vals.array.items) |x| {
                            const v = wire.json_str(x, "value");
                            if (v.len == 0) continue;
                            const n = wire.json_str(x, "name");
                            const id_dup = try self.gpa.dupe(u8, v);
                            errdefer self.gpa.free(id_dup);
                            const name_dup = try self.gpa.dupe(u8, if (n.len > 0) n else v);
                            try self.saved_models.append(
                                self.gpa,
                                .{ .id = id_dup, .name = name_dup },
                            );
                        }
                    }
                }
            },
            .thought_level, .thinking_level => {
                // Record the exact config id reported by this ACP version (`thought_level` on 1.5,
                // `thinking_level` on 1.4.1).
                try set_owned(self.gpa, &self.level_config, id_str);
                if (cur.len > 0) try set_owned(self.gpa, &self.current_level, cur);
                if (wire.json_field(opt, "options")) |vals| {
                    if (vals == .array) {
                        for (self.saved_levels.items) |lvl| self.gpa.free(lvl);
                        self.saved_levels.clearRetainingCapacity();
                        for (vals.array.items) |x| {
                            const v = wire.json_str(x, "value");
                            if (v.len == 0) continue;
                            try self.saved_levels.append(self.gpa, try self.gpa.dupe(u8, v));
                        }
                    }
                }
            },
        }
    }
}

fn emit_ready(
    self: *const AcpAdapter,
    arena: Allocator,
    events: *std.ArrayList(wire.Event),
) Allocator.Error!void {
    const models = try arena.alloc(wire.ModelOption, self.saved_models.items.len);
    for (self.saved_models.items, 0..) |m, i| {
        models[i] = .{
            .id = try arena.dupe(u8, m.id),
            .name = try arena.dupe(u8, m.name),
        };
    }
    const levels = try arena.alloc([]const u8, self.saved_levels.items.len);
    for (self.saved_levels.items, 0..) |lvl, i| {
        levels[i] = try arena.dupe(u8, lvl);
    }
    try events.append(arena, .{
        .ready = .{
            .session_id = try arena.dupe(u8, self.session_id),
            .model = try arena.dupe(u8, self.current_model),
            .models = models,
            .levels = levels,
            .level_config = try arena.dupe(u8, self.level_config),
            .system_prompt_applied = self.supports_system_prompt_append and
                self.rules_block.len > 0,
            .mid_turn_steer = self.supports_mid_turn_steer,
        },
    });
}

fn decode_prompt_usage(
    self: *AcpAdapter,
    arena: Allocator,
    res: std.json.Value,
    events: *std.ArrayList(wire.Event),
) Allocator.Error!void {
    _ = self;
    const u = wire.json_field(res, "usage") orelse return;
    const inp = wire.json_optional_u64(u, "inputTokens");
    const out = wire.json_optional_u64(u, "outputTokens");
    const cr = wire.json_optional_u64(u, "cachedReadTokens");
    const cw = wire.json_optional_u64(u, "cachedWriteTokens");
    const th = wire.json_optional_u64(u, "thoughtTokens");
    try events.append(arena, .{
        .usage = .{
            .input = inp orelse 0,
            .output = out orelse 0,
            .cache_read = cr orelse 0,
            .cache_write = cw orelse 0,
            .thought = th orelse 0,
            .cost = 0,
            .reported = .{
                .input = inp != null,
                .output = out != null,
                .cache_read = cr != null,
                .cache_write = cw != null,
                .thought = th != null,
            },
        },
    });
}

fn decode_prompt_stop(
    self: *AcpAdapter,
    arena: Allocator,
    res: std.json.Value,
    events: *std.ArrayList(wire.Event),
) Allocator.Error!void {
    self.clear_tools();
    const sr_str = wire.json_str(res, "stopReason");
    const sr = std.meta.stringToEnum(StopReasonWire, sr_str) orelse .end_turn;
    switch (sr) {
        .end_turn => try events.append(arena, .{ .turn_end = .{ .stop = .end_turn } }),
        .cancelled => try events.append(arena, .{ .turn_end = .{ .stop = .cancelled } }),
        .max_tokens, .max_turn_requests => {
            try events.append(arena, .{ .turn_end = .{ .stop = .length } });
        },
        .refusal => try events.append(arena, .{
            .turn_end = .{
                .stop = .@"error",
                .message = REFUSAL_ERROR,
            },
        }),
    }
}

fn decode_error_response(
    self: *AcpAdapter,
    arena: Allocator,
    kind: PendingCall,
    err_val: std.json.Value,
    events: *std.ArrayList(wire.Event),
    replies: *std.ArrayList([]const u8),
) Allocator.Error!void {
    const raw_err = try wire.stringify_json_value(arena, err_val);
    const code = wire.json_i64(err_val, "code");
    const msg = wire.json_str(err_val, "message");

    if (kind == .authenticate) self.auth_in_flight = false;

    if (std.mem.indexOf(u8, raw_err, "SUBSCRIPTION_REQUIRED") != null) {
        try events.append(arena, .{
            .err = .{
                .class = .fatal,
                .message = SUBSCRIPTION_ERROR,
            },
        });
        return;
    }

    if (kind == .authenticate) {
        try events.append(arena, .{
            .auth_required = .{
                .url = "",
                .hint = try arena.dupe(u8, self.login_hint),
                .waiting = false,
            },
        });
        return;
    }

    if (code == AUTH_REQUIRED_CODE) {
        if ((kind == .session_new or kind == .session_resume) and
            !self.auth_in_flight and
            self.auth_attempts < AUTH_ATTEMPTS_MAX)
        {
            if (self.pick_auth_method()) |method_id| {
                self.auth_attempts += 1;
                self.auth_in_flight = true;
                try self.append_authenticate(arena, replies, method_id);
                try events.append(arena, .{
                    .auth_required = .{
                        .url = "",
                        .hint = try arena.dupe(u8, self.login_hint),
                        .waiting = true,
                    },
                });
                return;
            }
        }
        try events.append(arena, .{
            .auth_required = .{
                .url = "",
                .hint = try arena.dupe(u8, self.login_hint),
                .waiting = false,
            },
        });
        return;
    }

    // Safe fallback: if `session/resume` fails for any non-auth reason (unsupported method,
    // stale conversation id, etc.), fall back transparently to `session/new`.
    if (kind == .session_resume) {
        free_slice(self.gpa, &self.resume_session_id);
        if (code == METHOD_NOT_FOUND_CODE) {
            self.supports_session_resume = false;
        }
        self.inline_media_bytes = 0;
        self.stream_idle_stalls = 0;
        try self.append_session_new(arena, replies);
        return;
    }
    // agy lost the conversation (another app's session, or a subagent that ended): open a new
    // one, so the next prompt does not fail on the same id again.
    if (code == RESOURCE_NOT_FOUND_CODE) switch (kind) {
        .initialize, .authenticate, .session_new, .session_resume => {},
        .prompt, .steer_prompt, .set_model, .set_level => {
            // A second lost call of the same conversation finds the new one already asked for.
            if (self.session_id.len > 0) {
                free_slice(self.gpa, &self.session_id);
                self.inline_media_bytes = 0;
                self.stream_idle_stalls = 0;
                self.clear_tools();
                self.pending_config = 0;
                self.ready_deferred = false;
                try self.append_session_new(arena, replies);
            }
            if ((kind == .prompt or kind == .steer_prompt) and !self.has_pending_prompt()) {
                try events.append(arena, .{
                    .turn_end = .{ .stop = .@"error", .message = CONVERSATION_LOST_ERROR },
                });
            } else {
                try events.append(arena, .{
                    .err = .{ .class = .turn, .message = CONVERSATION_LOST_ERROR },
                });
            }
            return;
        },
    };
    // agy 1.5.31 refuses further prompts once saved inline media exceeds 25,165,824 bytes
    // (24 MiB after base64). Open a fresh conversation so the next turn recovers automatically.
    if ((kind == .prompt or kind == .steer_prompt) and
        (is_inline_media_budget_error(msg) or is_inline_media_budget_error(raw_err)))
    {
        if (self.session_id.len > 0) {
            free_slice(self.gpa, &self.session_id);
            self.inline_media_bytes = 0;
            self.stream_idle_stalls = 0;
            self.clear_tools();
            self.pending_config = 0;
            self.ready_deferred = false;
            try self.append_session_new(arena, replies);
        }
        if (!self.has_pending_prompt()) {
            try events.append(arena, .{
                .turn_end = .{ .stop = .@"error", .message = INLINE_MEDIA_BUDGET_ERROR },
            });
        } else {
            try events.append(arena, .{
                .err = .{ .class = .turn, .message = INLINE_MEDIA_BUDGET_ERROR },
            });
        }
        return;
    }
    if ((kind == .prompt or kind == .steer_prompt) and
        self.inline_media_bytes > 0 and
        (is_stream_idle_timeout_error(msg) or is_stream_idle_timeout_error(raw_err)))
    {
        self.stream_idle_stalls += 1;
        if (self.stream_idle_stalls >= STREAM_IDLE_STALL_ROLLOVER_THRESHOLD) {
            if (self.session_id.len > 0) {
                free_slice(self.gpa, &self.session_id);
                self.inline_media_bytes = 0;
                self.stream_idle_stalls = 0;
                self.clear_tools();
                self.pending_config = 0;
                self.ready_deferred = false;
                try self.append_session_new(arena, replies);
            }
            if (!self.has_pending_prompt()) {
                try events.append(arena, .{
                    .turn_end = .{ .stop = .@"error", .message = STREAM_IDLE_MEDIA_ROLLOVER_ERROR },
                });
            } else {
                try events.append(arena, .{
                    .err = .{ .class = .turn, .message = STREAM_IDLE_MEDIA_ROLLOVER_ERROR },
                });
            }
            return;
        }
        if (self.stream_idle_stalls >= STREAM_IDLE_STALL_WARN_THRESHOLD) {
            try events.append(arena, .{
                .err = .{ .class = .turn, .message = STREAM_IDLE_MEDIA_WARN_ERROR },
            });
        }
    }
    if (kind == .prompt or kind == .steer_prompt) {
        if (parse_quota_error(msg) orelse parse_quota_error(raw_err)) |quota| {
            const quota_text = try format_quota_error(arena, quota);
            try events.append(arena, .{
                .limit = .{
                    .text = quota_text,
                    .resets_at = quota.resets_at_secs,
                    .status = .rejected,
                },
            });
            if (!self.has_pending_prompt()) {
                self.cancel_in_flight = false;
                self.clear_tools();
                try events.append(arena, .{
                    .turn_end = .{ .stop = .@"error", .message = quota_text },
                });
            }
            return;
        }
    }

    const display = if (msg.len > 0)
        try arena.dupe(u8, msg)
    else
        try arena.dupe(u8, "ACP request failed");
    switch (kind) {
        .initialize, .authenticate, .session_new, .session_resume => {
            try events.append(arena, .{
                .err = .{ .class = .fatal, .message = display },
            });
        },
        .prompt, .steer_prompt => {
            if (kind == .steer_prompt and code == METHOD_NOT_FOUND_CODE) {
                self.supports_mid_turn_steer = false;
            }
            if (!self.has_pending_prompt()) {
                self.cancel_in_flight = false;
                self.clear_tools();
                try events.append(arena, .{
                    .turn_end = .{ .stop = .@"error", .message = display },
                });
            } else {
                try events.append(arena, .{
                    .err = .{ .class = .turn, .message = display },
                });
            }
        },
        .set_model, .set_level => {
            try events.append(arena, .{
                .err = .{ .class = .turn, .message = display },
            });
            if (self.pending_config > 0) self.pending_config -= 1;
            if (self.ready_deferred and self.pending_config == 0) {
                self.ready_deferred = false;
                try self.emit_ready(arena, events);
            }
        },
    }
}

fn append_call(
    self: *AcpAdapter,
    arena: Allocator,
    lines: *std.ArrayList([]const u8),
    kind: PendingCall,
    method: []const u8,
    params_json: []const u8,
) Allocator.Error!void {
    self.next_id += 1;
    const id = self.next_id;
    try self.pending_calls.put(self.gpa, id, kind);

    var buf: std.ArrayList(u8) = .empty;
    try buf.appendSlice(arena, "{\"jsonrpc\":\"2.0\",\"id\":");
    try buf.print(arena, "{d}", .{id});
    try buf.appendSlice(arena, ",\"method\":");
    try wire.append_json_string(&buf, arena, method);
    try buf.appendSlice(arena, ",\"params\":");
    try buf.appendSlice(arena, params_json);
    try buf.append(arena, '}');
    try lines.append(arena, buf.items);
}

fn append_authenticate(
    self: *AcpAdapter,
    arena: Allocator,
    lines: *std.ArrayList([]const u8),
    method_id: []const u8,
) Allocator.Error!void {
    var params: std.ArrayList(u8) = .empty;
    try params.appendSlice(arena, "{\"methodId\":");
    try wire.append_json_string(&params, arena, method_id);
    try params.append(arena, '}');
    try self.append_call(arena, lines, .authenticate, "authenticate", params.items);
}

fn append_antigravity_meta(
    self: *const AcpAdapter,
    arena: Allocator,
    params: *std.ArrayList(u8),
) Allocator.Error!void {
    const emit_prompt = self.supports_system_prompt_append and self.rules_block.len > 0;
    const emit_eager = self.supports_eager_mcp_servers;
    if (!emit_prompt and !emit_eager) return;

    try params.appendSlice(arena, ",\"_meta\":{\"antigravity\":{");
    if (emit_prompt) {
        try params.appendSlice(arena, "\"systemPrompt\":{\"append\":");
        try wire.append_json_string(params, arena, self.rules_block);
        try params.append(arena, '}');
    }
    if (emit_eager) {
        if (emit_prompt) try params.append(arena, ',');
        try params.appendSlice(arena, "\"eagerMcpServers\":[\"ymir\"]");
    }
    try params.appendSlice(arena, "}}");
}

fn append_session_new(
    self: *AcpAdapter,
    arena: Allocator,
    lines: *std.ArrayList([]const u8),
) Allocator.Error!void {
    var params: std.ArrayList(u8) = .empty;
    try params.appendSlice(arena, "{\"cwd\":");
    try wire.append_json_string(&params, arena, self.cwd);
    try params.appendSlice(arena, ",\"mcpServers\":[]");
    try self.append_antigravity_meta(arena, &params);
    try params.append(arena, '}');
    try self.append_call(arena, lines, .session_new, "session/new", params.items);
}
fn append_session_start(
    self: *AcpAdapter,
    arena: Allocator,
    lines: *std.ArrayList([]const u8),
) Allocator.Error!void {
    if (self.supports_session_resume and self.resume_session_id.len > 0) {
        try self.append_session_resume(arena, lines);
    } else {
        free_slice(self.gpa, &self.resume_session_id);
        try self.append_session_new(arena, lines);
    }
}

fn append_session_resume(
    self: *AcpAdapter,
    arena: Allocator,
    lines: *std.ArrayList([]const u8),
) Allocator.Error!void {
    var params: std.ArrayList(u8) = .empty;
    try params.appendSlice(arena, "{\"sessionId\":");
    try wire.append_json_string(&params, arena, self.resume_session_id);
    try params.appendSlice(arena, ",\"cwd\":");
    try wire.append_json_string(&params, arena, self.cwd);
    try params.appendSlice(arena, ",\"mcpServers\":[]");
    try self.append_antigravity_meta(arena, &params);
    try params.append(arena, '}');
    try self.append_call(arena, lines, .session_resume, "session/resume", params.items);
}

fn append_prompt_call(
    self: *AcpAdapter,
    arena: Allocator,
    lines: *std.ArrayList([]const u8),
    kind: PendingCall,
    prompt: wire.PromptCommand,
) Allocator.Error!void {
    var params: std.ArrayList(u8) = .empty;
    try params.appendSlice(arena, "{\"sessionId\":");
    try wire.append_json_string(&params, arena, self.session_id);
    try params.appendSlice(arena, ",\"prompt\":[");
    for (prompt.blocks, 0..) |blk, i| {
        if (i > 0) try params.append(arena, ',');
        switch (blk) {
            .text => |t| {
                try params.appendSlice(arena, "{\"type\":\"text\",\"text\":");
                try wire.append_json_string(&params, arena, t);
                try params.append(arena, '}');
            },
            .image => |img| {
                self.inline_media_bytes +|= img.data.len;
                try params.appendSlice(arena, "{\"type\":\"image\",\"data\":");
                try wire.append_json_string(&params, arena, img.data);
                try params.appendSlice(arena, ",\"mimeType\":");
                try wire.append_json_string(&params, arena, img.media_type);
                try params.append(arena, '}');
            },
        }
    }
    try params.appendSlice(arena, "]}");
    try self.append_call(arena, lines, kind, "session/prompt", params.items);
}

fn apply_initialize_capabilities(self: *AcpAdapter, res: std.json.Value) void {
    const caps = wire.json_field(res, "agentCapabilities");
    const meta = wire.json_field(caps, "_meta");
    const agy_meta = wire.json_field(meta, "antigravity");
    const sys_prompt = wire.json_field(agy_meta, "systemPrompt");
    self.supports_system_prompt_append = wire.json_bool(sys_prompt, "append");
    const sess_caps = wire.json_field(caps, "sessionCapabilities");
    const resume_cap = wire.json_field(sess_caps, "resume");
    const resume_via_caps = if (resume_cap) |rc| switch (rc) {
        .object => true,
        .bool => |b| b,
        else => false,
    } else false;
    self.supports_session_resume = resume_via_caps or wire.json_bool(agy_meta, "sessionResume");

    const agent_info = wire.json_field(res, "agentInfo");
    const agent_name = wire.json_str(agent_info, "name");
    const agent_ver = wire.json_str(agent_info, "version");
    const is_antigravity = std.mem.indexOf(u8, agent_name, "Antigravity") != null;
    const parsed_ver = descriptor.Semver.parse(agent_ver);
    const ver_ok = if (parsed_ver) |ver|
        ver.at_least(.{ .major = 1, .minor = 5, .patch = 0 })
    else
        false;
    const eager_ver_ok = if (parsed_ver) |ver|
        ver.at_least(.{ .major = 1, .minor = 5, .patch = 26 })
    else
        false;
    self.supports_mid_turn_steer = self.supports_system_prompt_append or
        (is_antigravity and ver_ok);
    self.supports_eager_mcp_servers = is_antigravity and eager_ver_ok;
}

fn has_pending_prompt(self: *const AcpAdapter) bool {
    var it = self.pending_calls.valueIterator();
    while (it.next()) |kind| {
        if (kind.* == .prompt or kind.* == .steer_prompt) return true;
    }
    return false;
}

fn apply_auth_methods(self: *AcpAdapter, res: std.json.Value) Allocator.Error!void {
    self.clear_auth_methods();
    const methods_val = wire.json_field(res, "authMethods") orelse return;
    if (methods_val != .array) return;
    for (methods_val.array.items) |item| {
        if (self.auth_methods.items.len >= AUTH_METHODS_MAX) break;
        const id = wire.json_str(item, "id");
        if (id.len == 0) continue;
        const kind_str = wire.json_str(item, "type");
        if (kind_str.len > 0 and std.meta.stringToEnum(AuthMethodType, kind_str) == null) {
            continue;
        }
        try self.auth_methods.append(self.gpa, try self.gpa.dupe(u8, id));
    }
}

fn pick_auth_method(self: *const AcpAdapter) ?[]const u8 {
    for (self.auth_methods.items) |id| {
        if (std.mem.eql(u8, id, PREFERRED_AUTH_METHOD)) return id;
    }
    if (self.auth_methods.items.len > 0) return self.auth_methods.items[0];
    return null;
}

fn clear_auth_methods(self: *AcpAdapter) void {
    for (self.auth_methods.items) |id| self.gpa.free(id);
    self.auth_methods.clearRetainingCapacity();
}

fn append_set_config(
    self: *AcpAdapter,
    arena: Allocator,
    lines: *std.ArrayList([]const u8),
    kind: PendingCall,
    config_id: []const u8,
    value: []const u8,
) Allocator.Error!void {
    var params: std.ArrayList(u8) = .empty;
    try params.appendSlice(arena, "{\"sessionId\":");
    try wire.append_json_string(&params, arena, self.session_id);
    try params.appendSlice(arena, ",\"configId\":");
    try wire.append_json_string(&params, arena, config_id);
    try params.appendSlice(arena, ",\"value\":");
    try wire.append_json_string(&params, arena, value);
    try params.append(arena, '}');
    try self.append_call(arena, lines, kind, "session/set_config_option", params.items);
}

const QuotaErrorInfo = struct {
    resets_at_secs: i64 = 0,
    reset_timestamp: []const u8 = "",
    reset_delay: []const u8 = "",
};

fn format_quota_error(arena: Allocator, info: QuotaErrorInfo) Allocator.Error![]const u8 {
    if (info.reset_timestamp.len > 0) {
        return std.fmt.allocPrint(
            arena,
            "Antigravity quota exhausted (resets at {s})",
            .{info.reset_timestamp},
        );
    }
    if (info.reset_delay.len > 0) {
        return std.fmt.allocPrint(
            arena,
            "Antigravity quota exhausted (retry in {s})",
            .{info.reset_delay},
        );
    }
    return arena.dupe(u8, "Antigravity quota exhausted");
}

/// Parses 429 quota error details from either HTTP JSON bodies (`"reason": "QUOTA_EXHAUSTED"`,
/// `"quotaResetTimeStamp": "...Z"`) or Go map strings (`reason:QUOTA_EXHAUSTED`).
const QuotaReason = enum {
    QUOTA_EXHAUSTED,
    RESOURCE_EXHAUSTED,
};

fn parse_quota_error(text: []const u8) ?QuotaErrorInfo {
    const reason = extract_kv_token(text, "reason");
    const is_quota_reason = if (reason) |r|
        std.meta.stringToEnum(QuotaReason, r) != null
    else
        false;
    const reset_ts = extract_kv_token(text, "quotaResetTimeStamp") orelse "";
    const reset_delay = extract_kv_token(text, "quotaResetDelay") orelse
        extract_kv_token(text, "retryDelay") orelse "";

    if (!is_quota_reason and reset_ts.len == 0) return null;

    const resets_at_secs: i64 = if (reset_ts.len > 0) blk: {
        const ms = public_usage.iso_ms(reset_ts) orelse break :blk 0;
        break :blk @divFloor(ms, 1000);
    } else 0;

    return .{
        .resets_at_secs = resets_at_secs,
        .reset_timestamp = if (resets_at_secs > 0) reset_ts else "",
        .reset_delay = reset_delay,
    };
}

/// Extracts a scalar token value for `key` from JSON (`"key": "val"`, escaped or unescaped) or
/// Go map (`key:val`) text, stopping at JSON/Go-map delimiters.
fn extract_kv_token(text: []const u8, key: []const u8) ?[]const u8 {
    var search_from: usize = 0;
    while (search_from < text.len) {
        const rel = std.mem.indexOf(u8, text[search_from..], key) orelse return null;
        const start = search_from + rel;
        search_from = start + key.len;

        if (start > 0) {
            const prev = text[start - 1];
            if (std.ascii.isAlphanumeric(prev) or prev == '_') continue;
        }
        var i = start + key.len;
        if (i < text.len and text[i] == '\\') i += 1;
        if (i < text.len and text[i] == '"') i += 1;
        while (i < text.len and (text[i] == ' ' or text[i] == '\t')) : (i += 1) {}
        if (i >= text.len or text[i] != ':') continue;
        i += 1;
        while (i < text.len and (text[i] == ' ' or text[i] == '\t')) : (i += 1) {}
        if (i < text.len and text[i] == '\\') i += 1;
        if (i < text.len and text[i] == '"') i += 1;

        const val_start = i;
        while (i < text.len) : (i += 1) {
            switch (text[i]) {
                '"', '\\', ',', '}', ']', ' ', '\t', '\r', '\n' => break,
                else => {},
            }
        }
        if (i > val_start) return text[val_start..i];
    }
    return null;
}
fn contains_ci(text: []const u8, needle_lower: []const u8) bool {
    if (text.len < needle_lower.len) return false;
    const limit = text.len - needle_lower.len + 1;
    for (0..limit) |start| {
        var matched = true;
        for (needle_lower, 0..) |ch, i| {
            if (std.ascii.toLower(text[start + i]) != ch) {
                matched = false;
                break;
            }
        }
        if (matched) return true;
    }
    return false;
}

fn is_stream_idle_timeout_error(text: []const u8) bool {
    return contains_ci(text, "stream_idle_timeout") or contains_ci(text, "stream idle timeout");
}

fn is_inline_media_budget_error(text: []const u8) bool {
    const needle = "request inline media budget exceeded";
    if (text.len < needle.len) return false;
    const limit = text.len - needle.len + 1;
    for (0..limit) |start| {
        var matched = true;
        for (needle, 0..) |ch, i| {
            if (std.ascii.toLower(text[start + i]) != ch) {
                matched = false;
                break;
            }
        }
        if (matched) return true;
    }
    return false;
}
fn map_tool_name(self: *const AcpAdapter, raw_name: []const u8, raw_title: []const u8) []const u8 {
    // A present name decides: the title is written from the model's arguments, so a native
    // tool titled "Run echo codemode" must not pass as codemode.
    if (raw_name.len > 0) {
        if (std.mem.eql(u8, raw_name, self.tool_name)) return wire.CODEMODE_TOOL;
        return raw_name;
    }
    // No name: only an exact codemode title passes, the tool name or the `Run <name>` title
    // that agy writes for it. A suffix match would let a native `Run echo mcp_ymir_codemode`
    // pass.
    if (std.mem.eql(u8, raw_title, self.tool_name)) return wire.CODEMODE_TOOL;
    if (std.mem.cutPrefix(u8, raw_title, "Run ")) |rest| {
        if (std.mem.eql(u8, rest, self.tool_name)) return wire.CODEMODE_TOOL;
    }
    if (raw_title.len > 0) return raw_title;
    return "tool";
}

fn extract_tool_args_json(arena: Allocator, obj: ?std.json.Value) Allocator.Error![]u8 {
    if (wire.json_field(obj, "rawInput")) |inp| {
        if (inp != .null) return stringify_tool_input_json(arena, inp);
    }
    if (wire.json_field(obj, "args")) |args| {
        if (args != .null) return stringify_tool_input_json(arena, args);
    }
    return arena.dupe(u8, "{}");
}

fn stringify_tool_input_json(arena: Allocator, val: std.json.Value) Allocator.Error![]u8 {
    if (val != .object or !val.object.contains("toolSummary")) {
        return wire.stringify_json_value(arena, val);
    }
    var out: std.ArrayList(u8) = .empty;
    try out.append(arena, '{');
    var first = true;
    var it = val.object.iterator();
    while (it.next()) |entry| {
        if (std.mem.eql(u8, entry.key_ptr.*, "toolSummary")) continue;
        if (!first) try out.append(arena, ',');
        first = false;
        try wire.append_json_string(&out, arena, entry.key_ptr.*);
        try out.append(arena, ':');
        const val_json = try wire.stringify_json_value(arena, entry.value_ptr.*);
        try out.appendSlice(arena, val_json);
    }
    try out.append(arena, '}');
    return out.items;
}

fn extract_acp_tool_result(arena: Allocator, upd: std.json.Value) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    if (wire.json_field(upd, "content")) |content_val| {
        if (content_val == .array) {
            for (content_val.array.items) |item| {
                if (out.items.len >= SESSION_UPDATE_TEXT_MAX_BYTES) break;
                const ct_str = wire.json_str(item, "type");
                const ctype = std.meta.stringToEnum(ToolContentType, ct_str) orelse continue;
                switch (ctype) {
                    .content => {
                        const inner = wire.json_field(item, "content") orelse continue;
                        const it_str = wire.json_str(inner, "type");
                        const itype = std.meta.stringToEnum(InnerContentType, it_str) orelse
                            continue;
                        if (itype == .text) {
                            try append_capped_utf8(
                                &out,
                                arena,
                                wire.json_str(inner, "text"),
                                SESSION_UPDATE_TEXT_MAX_BYTES,
                            );
                        }
                    },
                    .diff => {
                        if (out.items.len > 0) {
                            try append_capped_utf8(
                                &out,
                                arena,
                                "\n",
                                SESSION_UPDATE_TEXT_MAX_BYTES,
                            );
                        }
                        try append_capped_utf8(
                            &out,
                            arena,
                            "changed ",
                            SESSION_UPDATE_TEXT_MAX_BYTES,
                        );
                        try append_capped_utf8(
                            &out,
                            arena,
                            wire.json_str(item, "path"),
                            SESSION_UPDATE_TEXT_MAX_BYTES,
                        );
                    },
                }
            }
        }
    }
    if (out.items.len > 0) return out.items;
    if (wire.json_field(upd, "rawOutput")) |ro| {
        return switch (ro) {
            .string => |s| arena.dupe(u8, cap_utf8_bytes(s, SESSION_UPDATE_TEXT_MAX_BYTES)),
            .null => arena.dupe(u8, ""),
            else => blk: {
                const raw = try wire.stringify_json_value(arena, ro);
                break :blk raw[0..cap_utf8_bytes(raw, SESSION_UPDATE_TEXT_MAX_BYTES).len];
            },
        };
    }
    return arena.dupe(u8, "");
}

fn cap_utf8_bytes(s: []const u8, max_bytes: usize) []const u8 {
    if (s.len <= max_bytes) return s;
    var end = max_bytes;
    while (end > 0 and (s[end] & 0xC0) == 0x80) : (end -= 1) {}
    return s[0..end];
}

fn append_capped_utf8(
    out: *std.ArrayList(u8),
    arena: Allocator,
    src: []const u8,
    max_bytes: usize,
) Allocator.Error!void {
    if (out.items.len >= max_bytes) return;
    const rem = max_bytes - out.items.len;
    try out.appendSlice(arena, cap_utf8_bytes(src, rem));
}

fn format_permission_reply(
    arena: Allocator,
    raw_rpc_id: []const u8,
    option_id: []const u8,
) Allocator.Error![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    try buf.appendSlice(arena, "{\"jsonrpc\":\"2.0\",\"id\":");
    try buf.appendSlice(arena, raw_rpc_id);
    if (option_id.len == 0) {
        try buf.appendSlice(arena, ",\"result\":{\"outcome\":{\"outcome\":\"cancelled\"}}}");
    } else {
        try buf.appendSlice(
            arena,
            ",\"result\":{\"outcome\":{\"outcome\":\"selected\",\"optionId\":",
        );
        try wire.append_json_string(&buf, arena, option_id);
        try buf.appendSlice(arena, "}}}");
    }
    return buf.items;
}

fn put_ask(self: *AcpAdapter, id: []const u8, ask: PendingAsk) Allocator.Error!void {
    if (self.pending_asks.fetchRemove(id)) |old| {
        var old_val = old.value;
        old_val.deinit(self.gpa);
        self.gpa.free(old.key);
    }
    const key = try self.gpa.dupe(u8, id);
    errdefer self.gpa.free(key);
    try self.pending_asks.put(self.gpa, key, ask);
}

fn clear_asks(self: *AcpAdapter) void {
    var it = self.pending_asks.iterator();
    while (it.next()) |kv| {
        self.gpa.free(kv.key_ptr.*);
        kv.value_ptr.deinit(self.gpa);
    }
    self.pending_asks.clearRetainingCapacity();
}

fn clear_tools(self: *AcpAdapter) void {
    var it = self.open_tools.iterator();
    while (it.next()) |kv| {
        self.gpa.free(kv.key_ptr.*);
        self.gpa.free(kv.value_ptr.name);
    }
    self.open_tools.clearRetainingCapacity();
}

fn clear_saved_options(self: *AcpAdapter) void {
    for (self.saved_models.items) |m| {
        self.gpa.free(m.id);
        self.gpa.free(m.name);
    }
    self.saved_models.clearRetainingCapacity();
    for (self.saved_levels.items) |lvl| self.gpa.free(lvl);
    self.saved_levels.clearRetainingCapacity();
}

fn set_owned(gpa: Allocator, slot: *[]u8, value: []const u8) Allocator.Error!void {
    if (value.len == 0) {
        free_slice(gpa, slot);
        return;
    }
    const dup = try gpa.dupe(u8, value);
    if (slot.*.len > 0) gpa.free(slot.*);
    slot.* = dup;
}

fn free_slice(gpa: Allocator, slot: *[]u8) void {
    if (slot.*.len > 0) {
        gpa.free(slot.*);
        slot.* = &.{};
    }
}

fn dupe_optional(gpa: Allocator, value: []const u8) Allocator.Error![]u8 {
    if (value.len == 0) return &.{};
    return gpa.dupe(u8, value);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;
const GOLDEN_AGY_SESSION = @embedFile("testdata/antigravity/session.jsonl");

// no reference test: src/agent/antigravity.odin does not exist at a0301b53d
test "wire_acp: golden agy 1.5.20 trace covers init, thought_level, perm and tool" {
    var adapter = try AcpAdapter.init(testing.allocator, DEFAULT_TOOL_NAME, DEFAULT_LOGIN_HINT);
    defer adapter.deinit();

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // 1. start sends initialize with all clientCapabilities false and clientInfo.
    const start_out = try adapter.encode(arena, .{
        .start = .{
            .cwd = "/workspace",
            .level = "low",
            .client_name = "ymir",
            .client_version = "0.1.0",
        },
    });
    try testing.expectEqual(@as(usize, 1), start_out.lines.len);
    try testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":" ++
            "{\"protocolVersion\":1,\"clientCapabilities\":" ++
            "{\"fs\":{\"readTextFile\":false,\"writeTextFile\":false}," ++
            "\"terminal\":false},\"clientInfo\":{\"name\":\"ymir\",\"version\":\"0.1.0\"}}}",
        start_out.lines[0],
    );

    var saw_session_new_req = false;
    var saw_set_thought_level_req = false;
    var saw_ready = false;
    var saw_permission = false;
    var saw_tool_start: usize = 0;
    var saw_tool_end: usize = 0;
    var saw_text = false;
    var saw_usage = false;
    var saw_turn_end = false;
    var context_updates: usize = 0;

    var lines = std.mem.splitScalar(u8, GOLDEN_AGY_SESSION, '\n');
    while (lines.next()) |raw_line| {
        const out = try adapter.decode(arena, raw_line);

        for (out.lines) |reply| {
            if (std.mem.indexOf(u8, reply, "\"method\":\"session/new\"") != null) {
                saw_session_new_req = true;
                try testing.expectEqualStrings(
                    "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"session/new\"," ++
                        "\"params\":{\"cwd\":\"/workspace\",\"mcpServers\":[]}}",
                    reply,
                );
            } else if (std.mem.indexOf(
                u8,
                reply,
                "\"method\":\"session/set_config_option\"",
            ) != null) {
                saw_set_thought_level_req = true;
                // Must use discovered `thought_level`, NOT hardcoded `thinking_level`.
                try testing.expectEqualStrings(
                    "{\"jsonrpc\":\"2.0\",\"id\":3," ++
                        "\"method\":\"session/set_config_option\",\"params\":" ++
                        "{\"sessionId\":\"00000000-0000-4000-8000-000000000002\"," ++
                        "\"configId\":\"thought_level\",\"value\":\"low\"}}",
                    reply,
                );
            }
        }

        for (out.events) |ev| {
            switch (ev) {
                .ready => |r| {
                    saw_ready = true;
                    try testing.expectEqualStrings(
                        "00000000-0000-4000-8000-000000000002",
                        r.session_id,
                    );
                    try testing.expectEqualStrings("gemini-4-neon", r.model);
                    try testing.expectEqualStrings("thought_level", r.level_config);
                    try testing.expect(r.models.len >= 2);
                    try testing.expectEqual(@as(usize, 4), r.levels.len);
                    try testing.expectEqualStrings("low", r.levels[0]);
                    try testing.expectEqualStrings("xhigh", r.levels[3]);

                    // After ready, issue prompt (id 4) matching the recorded prompt response id 4.
                    const prompt_out = try adapter.encode(arena, .{
                        .prompt = .{ .blocks = &.{.{
                            .text = "Call mcp_ymir_codemode with code return 1, " ++
                                "then reply OK.",
                        }} },
                    });
                    try testing.expectEqual(@as(usize, 1), prompt_out.lines.len);
                    try testing.expect(
                        std.mem.indexOf(u8, prompt_out.lines[0], "\"id\":4") != null,
                    );
                },
                .context => |ctx| {
                    context_updates += 1;
                    try testing.expectEqual(@as(u64, 1_048_576), ctx.size);
                    if (context_updates == 3) try testing.expectEqual(@as(u64, 6119), ctx.used);
                },
                .tool_start => |ts| {
                    saw_tool_start += 1;
                    try testing.expectEqualStrings("call_11494534925112710164", ts.id);
                    try testing.expectEqualStrings("codemode", ts.name);
                },
                .permission => |perm| {
                    saw_permission = true;
                    try testing.expectEqualStrings("1", perm.id);
                    try testing.expectEqualStrings("codemode", perm.tool);
                    try testing.expectEqual(@as(usize, 2), perm.options.len);
                    const ans = try adapter.encode(arena, .{
                        .permission_answer = .{ .id = perm.id, .allow = true },
                    });
                    try testing.expectEqual(@as(usize, 1), ans.lines.len);
                    // Preserves exact string JSON-RPC id `"1"`.
                    try testing.expectEqualStrings(
                        "{\"jsonrpc\":\"2.0\",\"id\":\"1\",\"result\":{\"outcome\":" ++
                            "{\"outcome\":\"selected\",\"optionId\":\"allow\"}}}",
                        ans.lines[0],
                    );
                },
                .tool_end => |te| {
                    saw_tool_end += 1;
                    try testing.expectEqualStrings("call_11494534925112710164", te.id);
                    try testing.expectEqualStrings("probe_ok", te.text);
                    try testing.expect(!te.is_error);
                },
                .text_delta => |td| {
                    saw_text = true;
                    try testing.expectEqualStrings("OK", td);
                },
                .usage => |u| {
                    saw_usage = true;
                    try testing.expectEqual(@as(u64, 8168), u.input);
                    try testing.expectEqual(@as(u64, 91), u.output);
                    try testing.expectEqual(@as(u64, 3884), u.cache_read);
                    try testing.expectEqual(@as(u64, 0), u.cache_write);
                    try testing.expectEqual(@as(u64, 54), u.thought);
                },
                .turn_end => |te| {
                    saw_turn_end = true;
                    try testing.expectEqual(wire.TurnStop.end_turn, te.stop);
                },
                else => {},
            }
        }
    }

    try testing.expect(saw_session_new_req);
    try testing.expect(saw_set_thought_level_req);
    try testing.expect(saw_ready);
    try testing.expect(saw_permission);
    try testing.expectEqual(@as(usize, 1), saw_tool_start);
    try testing.expectEqual(@as(usize, 1), saw_tool_end);
    try testing.expect(saw_text);
    try testing.expect(saw_usage);
    try testing.expect(saw_turn_end);
    try testing.expectEqual(@as(usize, 3), context_updates);
}

// no reference test: src/agent/antigravity.odin does not exist at a0301b53d
// no reference test: agy 1.5.23 answers -32002 (resource not found) for an unknown sessionId on
// session/prompt and session/set_config_option (`agy changelog`, 1.5.23).
test "wire_acp: -32002 on a prompt or a config change opens a new conversation" {
    var adapter = try AcpAdapter.init(testing.allocator, DEFAULT_TOOL_NAME, DEFAULT_LOGIN_HINT);
    defer adapter.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    _ = try adapter.encode(arena, .{ .start = .{ .cwd = "/w" } });
    _ = try adapter.decode(arena, "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}");
    _ = try adapter.decode(arena, "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":" ++
        "{\"sessionId\":\"s1\"}}");
    try testing.expectEqualStrings("s1", adapter.current_session_id());

    const blocks = [_]wire.Block{.{ .text = "hi" }};
    _ = try adapter.encode(arena, .{ .prompt = .{ .id = "p", .blocks = &blocks } });
    const lost = try adapter.decode(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"error\":{\"code\":-32002,\"message\":\"not found\"}}",
    );
    try testing.expectEqual(@as(usize, 1), lost.events.len);
    try testing.expectEqual(wire.TurnStop.@"error", lost.events[0].turn_end.stop);
    try testing.expectEqualStrings(CONVERSATION_LOST_ERROR, lost.events[0].turn_end.message);
    try testing.expectEqual(@as(usize, 1), lost.lines.len);
    try testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"session/new\"," ++
            "\"params\":{\"cwd\":\"/w\",\"mcpServers\":[]}}",
        lost.lines[0],
    );
    try testing.expectEqualStrings("", adapter.current_session_id());
    const again = try adapter.decode(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":4,\"result\":{\"sessionId\":\"s2\"}}",
    );
    try testing.expectEqualStrings("s2", again.events[0].ready.session_id);

    _ = try adapter.encode(arena, .{ .set_model = .{ .id = "gemini-4-carbon" } });
    const lost_config = try adapter.decode(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":5,\"error\":{\"code\":-32002,\"message\":\"not found\"}}",
    );
    try testing.expectEqual(@as(usize, 1), lost_config.events.len);
    try testing.expectEqual(wire.ErrorClass.turn, lost_config.events[0].err.class);
    try testing.expectEqualStrings(CONVERSATION_LOST_ERROR, lost_config.events[0].err.message);
    try testing.expectEqual(@as(usize, 1), lost_config.lines.len);
    try testing.expect(std.mem.find(u8, lost_config.lines[0], "\"id\":6,") != null);
    try testing.expect(std.mem.find(u8, lost_config.lines[0], "session/new") != null);
}

test "wire_acp: synthetic 1.4.1 level, perms, -32601, stops, auth and cancel" {
    var adapter = try AcpAdapter.init(testing.allocator, DEFAULT_TOOL_NAME, DEFAULT_LOGIN_HINT);
    defer adapter.deinit();

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Handshake discovering legacy `thinking_level` configId (no changes -> ready).
    _ = try adapter.encode(arena, .{ .start = .{ .cwd = "/w" } });
    const init_reply = try adapter.decode(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":1}}",
    );
    try testing.expectEqual(@as(usize, 1), init_reply.lines.len);

    const sn = try adapter.decode(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"sessionId\":\"sess-1\"," ++
            "\"configOptions\":[{\"id\":\"model\",\"currentValue\":\"gemini-4-neon\"," ++
            "\"options\":[{\"value\":\"gemini-4-neon\",\"name\":\"Neon\"}]}," ++
            "{\"id\":\"thinking_level\",\"currentValue\":\"medium\"," ++
            "\"options\":[{\"value\":\"low\"},{\"value\":\"medium\"}," ++
            "{\"value\":\"high\"}]}]}}",
    );
    try testing.expectEqual(@as(usize, 1), sn.events.len);
    try testing.expectEqualStrings("thinking_level", sn.events[0].ready.level_config);

    // set_level uses discovered `thinking_level`; same emits none; different emits.
    const same_lvl = try adapter.encode(arena, .{ .set_level = .{ .level = "medium" } });
    try testing.expectEqual(@as(usize, 0), same_lvl.lines.len);
    const diff_lvl = try adapter.encode(arena, .{ .set_level = .{ .level = "high" } });
    try testing.expectEqual(@as(usize, 1), diff_lvl.lines.len);
    try testing.expect(
        std.mem.indexOf(u8, diff_lvl.lines[0], "\"configId\":\"thinking_level\"") != null,
    );

    // Incoming fs/read_text_file and terminal/create must reply -32601.
    const fs_req = try adapter.decode(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":99,\"method\":\"fs/read_text_file\"," ++
            "\"params\":{\"path\":\"a.txt\"}}",
    );
    try testing.expectEqual(@as(usize, 0), fs_req.events.len);
    try testing.expectEqual(@as(usize, 1), fs_req.lines.len);
    try testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"id\":99," ++
            "\"error\":{\"code\":-32601,\"message\":\"Method not found\"}}",
        fs_req.lines[0],
    );

    // Permission precedence: allow_always beats allow_once; reject_once beats reject_always.
    const p1 = try adapter.decode(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":10,\"method\":\"session/request_permission\"," ++
            "\"params\":{\"toolCall\":{\"title\":\"Run mcp_ymir_codemode\"}," ++
            "\"options\":[{\"optionId\":\"o1\",\"kind\":\"allow_once\"}," ++
            "{\"optionId\":\"o2\",\"kind\":\"allow_always\"}," ++
            "{\"optionId\":\"r2\",\"kind\":\"reject_always\"}," ++
            "{\"optionId\":\"r1\",\"kind\":\"reject_once\"}]}}",
    );
    try testing.expectEqual(@as(usize, 1), p1.events.len);
    const ans_allow = try adapter.encode(
        arena,
        .{ .permission_answer = .{ .id = "10", .allow = true } },
    );
    try testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"id\":10,\"result\":" ++
            "{\"outcome\":{\"outcome\":\"selected\",\"optionId\":\"o2\"}}}",
        ans_allow.lines[0],
    );

    const p2 = try adapter.decode(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":11,\"method\":\"session/request_permission\"," ++
            "\"params\":{\"toolCall\":{\"title\":\"bash\"}," ++
            "\"options\":[{\"optionId\":\"r2\",\"kind\":\"reject_always\"}," ++
            "{\"optionId\":\"r1\",\"kind\":\"reject_once\"}]}}",
    );
    try testing.expectEqualStrings("bash", p2.events[0].permission.tool);
    const ans_deny = try adapter.encode(
        arena,
        .{ .permission_answer = .{ .id = "11", .allow = false } },
    );
    try testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"id\":11,\"result\":" ++
            "{\"outcome\":{\"outcome\":\"selected\",\"optionId\":\"r1\"}}}",
        ans_deny.lines[0],
    );

    // agent_thought_chunk -> thinking_delta.
    const th = try adapter.decode(
        arena,
        "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"update\":" ++
            "{\"sessionUpdate\":\"agent_thought_chunk\"," ++
            "\"content\":{\"type\":\"text\",\"text\":\"thinking\"}}}}",
    );
    try testing.expectEqualStrings("thinking", th.events[0].thinking_delta);

    // Cancel emits session/cancel AND cancels any open permission ask.
    _ = try adapter.decode(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":12,\"method\":\"session/request_permission\"," ++
            "\"params\":{\"toolCall\":{\"title\":\"edit\"}," ++
            "\"options\":[{\"optionId\":\"a\",\"kind\":\"allow_once\"}]}}",
    );
    const cancel_out = try adapter.encode(arena, .cancel);
    try testing.expectEqual(@as(usize, 2), cancel_out.lines.len);
    try testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"method\":\"session/cancel\",\"params\":{\"sessionId\":\"sess-1\"}}",
        cancel_out.lines[0],
    );
    try testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"id\":12,\"result\":{\"outcome\":{\"outcome\":\"cancelled\"}}}",
        cancel_out.lines[1],
    );

    // Prompt stopReasons: cancelled, max_tokens, max_turn_requests, refusal.
    const stop_cases = [_]struct { wire_reason: []const u8, expected: wire.TurnStop }{
        .{ .wire_reason = "cancelled", .expected = .cancelled },
        .{ .wire_reason = "max_tokens", .expected = .length },
        .{ .wire_reason = "max_turn_requests", .expected = .length },
        .{ .wire_reason = "refusal", .expected = .@"error" },
    };
    for (stop_cases) |sc| {
        _ = try adapter.encode(arena, .{ .prompt = .{ .blocks = &.{.{ .text = "hi" }} } });
        const line = try std.fmt.allocPrint(
            arena,
            "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"stopReason\":\"{s}\"}}}}",
            .{ adapter.next_id, sc.wire_reason },
        );
        const res = try adapter.decode(arena, line);
        try testing.expectEqual(@as(usize, 1), res.events.len);
        try testing.expectEqual(sc.expected, res.events[0].turn_end.stop);
    }

    // Error -32000 -> auth_required.
    _ = try adapter.encode(arena, .{ .prompt = .{ .blocks = &.{.{ .text = "hi" }} } });
    const auth_line = try std.fmt.allocPrint(
        arena,
        "{{\"jsonrpc\":\"2.0\",\"id\":{d}," ++
            "\"error\":{{\"code\":-32000,\"message\":\"not logged in\"}}}}",
        .{adapter.next_id},
    );
    const auth_ev = try adapter.decode(arena, auth_line);
    try testing.expectEqual(@as(usize, 1), auth_ev.events.len);
    try testing.expectEqualStrings(DEFAULT_LOGIN_HINT, auth_ev.events[0].auth_required.hint);

    // SUBSCRIPTION_REQUIRED -> fatal error with exact spec message.
    _ = try adapter.encode(arena, .{ .prompt = .{ .blocks = &.{.{ .text = "hi" }} } });
    const sub_line = try std.fmt.allocPrint(
        arena,
        "{{\"jsonrpc\":\"2.0\",\"id\":{d}," ++
            "\"error\":{{\"code\":-32001,\"message\":\"SUBSCRIPTION_REQUIRED\"}}}}",
        .{adapter.next_id},
    );
    const sub_ev = try adapter.decode(arena, sub_line);
    try testing.expectEqual(@as(usize, 1), sub_ev.events.len);
    try testing.expectEqual(wire.ErrorClass.fatal, sub_ev.events[0].err.class);
    try testing.expectEqualStrings(SUBSCRIPTION_ERROR, sub_ev.events[0].err.message);

    // stderr auth URL.
    const stderr_evs = try adapter.stderr_line(
        arena,
        "info: Open the following link to authenticate the ACP server: " ++
            "https://accounts.google.com/o/oauth2/auth?x=1\n",
    );
    try testing.expectEqual(@as(usize, 1), stderr_evs.len);
    try testing.expectEqualStrings(
        "https://accounts.google.com/o/oauth2/auth?x=1",
        stderr_evs[0].auth_required.url,
    );

    // Re-calling `start` when already initialized sends `session/new` directly (L5 fold).
    const reset_out = try adapter.encode(arena, .{ .start = .{ .cwd = "/w" } });
    try testing.expectEqual(@as(usize, 1), reset_out.lines.len);
    try testing.expect(
        std.mem.indexOf(u8, reset_out.lines[0], "\"method\":\"session/new\"") != null,
    );
}

test "acp: an auth-required error sends authenticate, then opens the session again" {
    var adapter = try AcpAdapter.init(testing.allocator, DEFAULT_TOOL_NAME, DEFAULT_LOGIN_HINT);
    defer adapter.deinit();

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Start sends initialize (id 1).
    const start_out = try adapter.encode(arena, .{ .start = .{ .cwd = "/w" } });
    try testing.expectEqual(@as(usize, 1), start_out.lines.len);

    // Initialize advertises authMethods; adapter prefers oauth-personal and sends session/new (2).
    const init_out = try adapter.decode(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":1," ++
            "\"authMethods\":[{\"id\":\"other-auth\"}," ++
            "{\"id\":\"oauth-personal\",\"name\":\"Log in with Google\"}]}}",
    );
    try testing.expectEqual(@as(usize, 1), init_out.lines.len);
    try testing.expect(
        std.mem.indexOf(u8, init_out.lines[0], "\"method\":\"session/new\"") != null,
    );

    try testing.expectEqual(@as(u64, 5 * 60_000), AUTH_WAIT_MS);

    // Error -32000 on session/new (id 2) sends authenticate (id 3) with methodId oauth-personal.
    const auth_out = try adapter.decode(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":2," ++
            "\"error\":{\"code\":-32000,\"message\":\"Authentication required\"}}",
    );
    try testing.expectEqual(@as(usize, 1), auth_out.lines.len);
    try testing.expect(
        std.mem.indexOf(u8, auth_out.lines[0], "\"method\":\"authenticate\"") != null,
    );
    try testing.expect(
        std.mem.indexOf(u8, auth_out.lines[0], "\"methodId\":\"oauth-personal\"") != null,
    );
    try testing.expectEqual(@as(usize, 1), auth_out.events.len);
    try testing.expect(auth_out.events[0].auth_required.waiting);

    // Answer to authenticate (id 3) repeats session/new (id 4).
    const retry_out = try adapter.decode(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{}}",
    );
    try testing.expectEqual(@as(usize, 1), retry_out.lines.len);
    try testing.expect(
        std.mem.indexOf(u8, retry_out.lines[0], "\"method\":\"session/new\"") != null,
    );

    // Second session/new (id 4) succeeds and emits ready.
    const ready_out = try adapter.decode(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":4,\"result\":{\"sessionId\":\"sess-auth-1\"," ++
            "\"configOptions\":[{\"id\":\"model\",\"currentValue\":\"gemini-4-neon\"," ++
            "\"options\":[{\"value\":\"gemini-4-neon\",\"name\":\"Neon\"}]}]}}",
    );
    try testing.expectEqual(@as(usize, 1), ready_out.events.len);
    try testing.expectEqualStrings("sess-auth-1", ready_out.events[0].ready.session_id);
}

test "acp: authenticate skips non-agent methods and stops on refusal or repeat -32000" {
    var adapter = try AcpAdapter.init(testing.allocator, DEFAULT_TOOL_NAME, DEFAULT_LOGIN_HINT);
    defer adapter.deinit();

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    _ = try adapter.encode(arena, .{ .start = .{ .cwd = "/w" } });
    _ = try adapter.decode(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":1," ++
            "\"authMethods\":[{\"id\":\"term-only\",\"type\":\"terminal\"}," ++
            "{\"id\":\"custom-oauth\",\"type\":\"agent\"}]}}",
    );

    // First -32000 picks custom-oauth (skipping terminal method).
    const auth_out = try adapter.decode(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":2," ++
            "\"error\":{\"code\":-32000,\"message\":\"Authentication required\"}}",
    );
    try testing.expectEqual(@as(usize, 1), auth_out.lines.len);
    try testing.expect(
        std.mem.indexOf(u8, auth_out.lines[0], "\"methodId\":\"custom-oauth\"") != null,
    );

    // Authenticate refusal emits non-waiting auth_required with hint and does not retry.
    const refused = try adapter.decode(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":3," ++
            "\"error\":{\"code\":-32603,\"message\":\"user declined\"}}",
    );
    try testing.expectEqual(@as(usize, 0), refused.lines.len);
    try testing.expectEqual(@as(usize, 1), refused.events.len);
    try testing.expect(!refused.events[0].auth_required.waiting);
    try testing.expectEqualStrings(DEFAULT_LOGIN_HINT, refused.events[0].auth_required.hint);

    // Fresh session/new: authenticate succeeds, but a second -32000 hits AUTH_ATTEMPTS_MAX.
    const reset = try adapter.encode(arena, .{ .start = .{ .cwd = "/w" } });
    try testing.expectEqual(@as(usize, 1), reset.lines.len);
    const sn_id = adapter.next_id;
    const req_auth = try adapter.decode(
        arena,
        try std.fmt.allocPrint(
            arena,
            "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"error\":{{\"code\":-32000,\"message\":\"no\"}}}}",
            .{sn_id},
        ),
    );
    try testing.expectEqual(@as(usize, 1), req_auth.lines.len);
    const auth_id = adapter.next_id;
    const after_auth = try adapter.decode(
        arena,
        try std.fmt.allocPrint(arena, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{}}}}", .{
            auth_id,
        }),
    );
    try testing.expectEqual(@as(usize, 1), after_auth.lines.len);
    const retry_sn_id = adapter.next_id;
    const second_fail = try adapter.decode(
        arena,
        try std.fmt.allocPrint(
            arena,
            "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"error\":{{\"code\":-32000,\"message\":\"no\"}}}}",
            .{retry_sn_id},
        ),
    );
    try testing.expectEqual(@as(usize, 0), second_fail.lines.len);
    try testing.expectEqual(@as(usize, 1), second_fail.events.len);
    try testing.expect(!second_fail.events[0].auth_required.waiting);
    try testing.expectEqualStrings(DEFAULT_LOGIN_HINT, second_fail.events[0].auth_required.hint);
}

test "wire_acp: golden 1.5.20 systemPrompt.append emits _meta and ready flags" {
    var adapter = try AcpAdapter.init(testing.allocator, DEFAULT_TOOL_NAME, DEFAULT_LOGIN_HINT);
    defer adapter.deinit();

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    _ = try adapter.encode(arena, .{
        .start = .{
            .cwd = "/workspace",
            .rules_block = "[ymir-rules]",
        },
    });

    var lines = std.mem.splitScalar(u8, GOLDEN_AGY_SESSION, '\n');
    const init_line = lines.next().?;
    const session_new_line = lines.next().?;

    const init_out = try adapter.decode(arena, init_line);
    try testing.expect(adapter.supports_system_prompt_append);
    try testing.expect(adapter.supports_mid_turn_steer);
    try testing.expectEqual(@as(usize, 1), init_out.lines.len);
    try testing.expect(std.mem.indexOf(
        u8,
        init_out.lines[0],
        "\"_meta\":{\"antigravity\":{\"systemPrompt\":{\"append\":\"[ymir-rules]\"}}}",
    ) != null);

    const ready_out = try adapter.decode(arena, session_new_line);
    try testing.expectEqual(@as(usize, 1), ready_out.events.len);
    try testing.expect(ready_out.events[0].ready.system_prompt_applied);
    try testing.expect(ready_out.events[0].ready.mid_turn_steer);

    _ = try adapter.encode(arena, .close);
    try testing.expect(!adapter.supports_system_prompt_append);
    try testing.expect(!adapter.supports_mid_turn_steer);
    try testing.expectEqual(@as(usize, 0), adapter.rules_block.len);
}

test "wire_acp: 1.4.1 without systemPrompt.append omits _meta and disables native steer" {
    var adapter = try AcpAdapter.init(testing.allocator, DEFAULT_TOOL_NAME, DEFAULT_LOGIN_HINT);
    defer adapter.deinit();

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    _ = try adapter.encode(arena, .{
        .start = .{
            .cwd = "/workspace",
            .rules_block = "[ymir-rules]",
        },
    });

    const init_out = try adapter.decode(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":1," ++
            "\"agentCapabilities\":{},\"agentInfo\":{\"name\":\"Antigravity ACP Server\"," ++
            "\"version\":\"1.4.1\"}}}",
    );
    try testing.expect(!adapter.supports_system_prompt_append);
    try testing.expect(!adapter.supports_mid_turn_steer);
    try testing.expectEqual(@as(usize, 1), init_out.lines.len);
    try testing.expect(std.mem.indexOf(u8, init_out.lines[0], "\"_meta\"") == null);

    const ready_out = try adapter.decode(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"sessionId\":\"s-141\"}}",
    );
    try testing.expectEqual(@as(usize, 1), ready_out.events.len);
    try testing.expect(!ready_out.events[0].ready.system_prompt_applied);
    try testing.expect(!ready_out.events[0].ready.mid_turn_steer);

    const steer_out = try adapter.encode(arena, .{
        .steer = .{ .blocks = &.{.{ .text = "mid-turn" }} },
    });
    try testing.expectEqual(@as(usize, 0), steer_out.lines.len);
}

test "wire_acp: native mid-turn steer tracks steer_prompt without ending main turn" {
    var adapter = try AcpAdapter.init(testing.allocator, DEFAULT_TOOL_NAME, DEFAULT_LOGIN_HINT);
    defer adapter.deinit();

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    _ = try adapter.encode(arena, .{ .start = .{ .cwd = "/workspace" } });
    var lines = std.mem.splitScalar(u8, GOLDEN_AGY_SESSION, '\n');
    _ = try adapter.decode(arena, lines.next().?);
    _ = try adapter.decode(arena, lines.next().?);
    try testing.expect(adapter.supports_mid_turn_steer);

    // Main prompt (id 3) and mid-turn steer (id 4).
    const prompt_out = try adapter.encode(arena, .{
        .prompt = .{ .blocks = &.{.{ .text = "main task" }} },
    });
    try testing.expectEqual(@as(usize, 1), prompt_out.lines.len);
    const prompt_id = adapter.next_id;

    const steer_out = try adapter.encode(arena, .{
        .steer = .{ .blocks = &.{.{ .text = "course correct" }} },
    });
    try testing.expectEqual(@as(usize, 1), steer_out.lines.len);
    const steer_id = adapter.next_id;
    try testing.expect(
        std.mem.indexOf(u8, steer_out.lines[0], "\"method\":\"session/prompt\"") != null,
    );
    try testing.expectEqual(PendingCall.steer_prompt, adapter.pending_calls.get(steer_id).?);

    // Completing steer_prompt while prompt is still pending must NOT emit turn_end.
    const steer_res = try adapter.decode(
        arena,
        try std.fmt.allocPrint(
            arena,
            "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"stopReason\":\"end_turn\"}}}}",
            .{steer_id},
        ),
    );
    try testing.expectEqual(@as(usize, 0), steer_res.events.len);

    // A -32601 error on a second steer clears supports_mid_turn_steer without ending main turn.
    _ = try adapter.encode(arena, .{
        .steer = .{ .blocks = &.{.{ .text = "another steer" }} },
    });
    const steer2_id = adapter.next_id;
    const steer_err = try adapter.decode(
        arena,
        try std.fmt.allocPrint(
            arena,
            "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"error\":{{\"code\":-32601,\"message\":\"no\"}}}}",
            .{steer2_id},
        ),
    );
    try testing.expect(!adapter.supports_mid_turn_steer);
    try testing.expectEqual(@as(usize, 1), steer_err.events.len);
    try testing.expectEqual(wire.ErrorClass.turn, steer_err.events[0].err.class);

    // Completing the main prompt emits turn_end as normal.
    const main_res = try adapter.decode(
        arena,
        try std.fmt.allocPrint(
            arena,
            "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"stopReason\":\"end_turn\"}}}}",
            .{prompt_id},
        ),
    );
    try testing.expectEqual(@as(usize, 1), main_res.events.len);
    try testing.expectEqual(wire.TurnStop.end_turn, main_res.events[0].turn_end.stop);
}

test "wire_acp: prompt completing before steer_prompt keeps turn open until last prompt ends" {
    var adapter = try AcpAdapter.init(testing.allocator, DEFAULT_TOOL_NAME, DEFAULT_LOGIN_HINT);
    defer adapter.deinit();

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    _ = try adapter.encode(arena, .{ .start = .{ .cwd = "/repo" } });
    _ = try adapter.decode(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":1," ++
            "\"agentCapabilities\":{\"_meta\":{\"antigravity\":" ++
            "{\"systemPrompt\":{\"append\":true}}}}," ++
            "\"agentInfo\":{\"name\":\"Antigravity ACP Server\",\"version\":\"1.5.30\"}}}",
    );
    _ = try adapter.decode(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"sessionId\":\"s1\"}}",
    );

    // Start main prompt, open a tool, then send two mid-turn steers.
    _ = try adapter.encode(arena, .{ .prompt = .{ .blocks = &.{.{ .text = "initial" }} } });
    const prompt_id = adapter.next_id;
    _ = try adapter.decode(
        arena,
        "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"s1\"," ++
            "\"update\":{\"sessionUpdate\":\"tool_call\",\"toolCallId\":\"c1\"," ++
            "\"name\":\"mcp_ymir_codemode\",\"status\":\"in_progress\"}}}",
    );
    _ = try adapter.encode(arena, .{ .steer = .{ .blocks = &.{.{ .text = "steer 1" }} } });
    const steer1_id = adapter.next_id;
    _ = try adapter.encode(arena, .{ .steer = .{ .blocks = &.{.{ .text = "steer 2" }} } });
    const steer2_id = adapter.next_id;

    // Antigravity resolves the original prompt first (with partial usage) while steers run.
    const p1_out = try adapter.decode(
        arena,
        try std.fmt.allocPrint(
            arena,
            "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"stopReason\":\"end_turn\"," ++
                "\"usage\":{{\"inputTokens\":100,\"outputTokens\":20}}}}}}",
            .{prompt_id},
        ),
    );
    try testing.expectEqual(@as(usize, 1), p1_out.events.len);
    try testing.expectEqual(@as(u64, 100), p1_out.events[0].usage.input);
    try testing.expect(adapter.open_tools.contains("c1"));

    // First steer resolves while second steer is still pending: still no turn_end.
    const s1_out = try adapter.decode(
        arena,
        try std.fmt.allocPrint(
            arena,
            "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"stopReason\":\"end_turn\"}}}}",
            .{steer1_id},
        ),
    );
    try testing.expectEqual(@as(usize, 0), s1_out.events.len);

    // Final steer completes: now turn_end fires and open tools clear.
    const s2_out = try adapter.decode(
        arena,
        try std.fmt.allocPrint(
            arena,
            "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"stopReason\":\"end_turn\"}}}}",
            .{steer2_id},
        ),
    );
    try testing.expectEqual(@as(usize, 1), s2_out.events.len);
    try testing.expectEqual(wire.TurnStop.end_turn, s2_out.events[0].turn_end.stop);
    try testing.expectEqual(@as(usize, 0), adapter.open_tools.count());

    // If main prompt finishes first and the sole remaining steer errors, emit turn_end error.
    _ = try adapter.encode(arena, .{ .prompt = .{ .blocks = &.{.{ .text = "second" }} } });
    const p2_id = adapter.next_id;
    _ = try adapter.encode(arena, .{ .steer = .{ .blocks = &.{.{ .text = "failing steer" }} } });
    const s3_id = adapter.next_id;
    const p2_out = try adapter.decode(
        arena,
        try std.fmt.allocPrint(
            arena,
            "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"stopReason\":\"end_turn\"}}}}",
            .{p2_id},
        ),
    );
    try testing.expectEqual(@as(usize, 0), p2_out.events.len);
    const s3_err = try adapter.decode(
        arena,
        try std.fmt.allocPrint(
            arena,
            "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"error\":{{\"code\":-32603,\"message\":\"boom\"}}}}",
            .{s3_id},
        ),
    );
    try testing.expectEqual(@as(usize, 1), s3_err.events.len);
    try testing.expectEqual(wire.TurnStop.@"error", s3_err.events[0].turn_end.stop);
    try testing.expectEqualStrings("boom", s3_err.events[0].turn_end.message);
}

test "wire_acp: toolSummary is stripped from rawInput while preserving other fields" {
    var adapter = try AcpAdapter.init(testing.allocator, DEFAULT_TOOL_NAME, DEFAULT_LOGIN_HINT);
    defer adapter.deinit();

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const tc_line =
        "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"s1\"," ++
        "\"update\":{\"sessionUpdate\":\"tool_call\",\"toolCallId\":\"c1\"," ++
        "\"name\":\"mcp_ymir_codemode\",\"status\":\"in_progress\"," ++
        "\"rawInput\":{\"code\":\"return 1\",\"toolSummary\":\"Run Lua\",\"extra\":42}}}}";
    const out = try adapter.decode(arena, tc_line);
    try testing.expectEqual(@as(usize, 1), out.events.len);
    const args_json = out.events[0].tool_start.args;
    try testing.expect(std.mem.indexOf(u8, args_json, "toolSummary") == null);

    var parsed = try std.json.parseFromSlice(std.json.Value, arena, args_json, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("return 1", wire.json_str(parsed.value, "code"));
    try testing.expectEqual(@as(i64, 42), wire.json_i64(parsed.value, "extra"));
}

test "wire_acp: oversized session/update text and tool result are capped" {
    var adapter = try AcpAdapter.init(testing.allocator, DEFAULT_TOOL_NAME, DEFAULT_LOGIN_HINT);
    defer adapter.deinit();

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const big = try arena.alloc(u8, SESSION_UPDATE_TEXT_MAX_BYTES + 1024);
    @memset(big, 'a');

    // Oversized agent_message_chunk is capped at SESSION_UPDATE_TEXT_MAX_BYTES.
    var msg_line: std.ArrayList(u8) = .empty;
    try msg_line.appendSlice(
        arena,
        "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"s1\"," ++
            "\"update\":{\"sessionUpdate\":\"agent_message_chunk\"," ++
            "\"content\":{\"type\":\"text\",\"text\":\"",
    );
    try msg_line.appendSlice(arena, big);
    try msg_line.appendSlice(arena, "\"}}}}");
    const msg_out = try adapter.decode(arena, msg_line.items);
    try testing.expectEqual(@as(usize, 1), msg_out.events.len);
    try testing.expectEqual(SESSION_UPDATE_TEXT_MAX_BYTES, msg_out.events[0].text_delta.len);

    // Oversized tool_call_update result is also capped at SESSION_UPDATE_TEXT_MAX_BYTES.
    _ = try adapter.decode(
        arena,
        "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"s1\"," ++
            "\"update\":{\"sessionUpdate\":\"tool_call\",\"toolCallId\":\"big1\"," ++
            "\"name\":\"mcp_ymir_codemode\",\"status\":\"in_progress\"}}}",
    );
    var res_line: std.ArrayList(u8) = .empty;
    try res_line.appendSlice(
        arena,
        "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"s1\"," ++
            "\"update\":{\"sessionUpdate\":\"tool_call_update\",\"toolCallId\":\"big1\"," ++
            "\"status\":\"completed\",\"content\":[{\"type\":\"content\"," ++
            "\"content\":{\"type\":\"text\",\"text\":\"",
    );
    try res_line.appendSlice(arena, big);
    try res_line.appendSlice(arena, "\"}}]}}}");
    const res_out = try adapter.decode(arena, res_line.items);
    try testing.expectEqual(@as(usize, 1), res_out.events.len);
    try testing.expectEqual(SESSION_UPDATE_TEXT_MAX_BYTES, res_out.events[0].tool_end.text.len);
}
test "wire_acp: 429 quota error in JSON or Go-map body preserves reset timestamp" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const Cases = [_]struct {
        msg: []const u8,
        want_resets_at: i64,
        want_substr: []const u8,
    }{
        .{
            .msg = "HTTP 429: {\"error\":{\"code\":429,\"details\":[" ++
                "{\"reason\":\"QUOTA_EXHAUSTED\"," ++
                "\"metadata\":{\"quotaResetTimeStamp\":\"2026-12-18T06:00:00Z\"}}]}}",
            .want_resets_at = 1797573600,
            .want_substr = "2026-12-18T06:00:00Z",
        },
        .{
            .msg = "HTTP 429:\n{\n  \"reason\": \"QUOTA_EXHAUSTED\",\n" ++
                "  \"quotaResetTimeStamp\": \"2026-12-18T06:00:00Z\"\n}",
            .want_resets_at = 1797573600,
            .want_substr = "2026-12-18T06:00:00Z",
        },
        .{
            .msg = "API error 429: map[reason:QUOTA_EXHAUSTED " ++
                "quotaResetTimeStamp:2026-12-18T06:00:00Z]",
            .want_resets_at = 1797573600,
            .want_substr = "2026-12-18T06:00:00Z",
        },
        .{
            .msg = "{\"reason\": \"QUOTA_EXHAUSTED\", \"quotaResetDelay\": \"120s\"}",
            .want_resets_at = 0,
            .want_substr = "retry in 120s",
        },
    };

    for (Cases) |tc| {
        var adapter = try AcpAdapter.init(testing.allocator, DEFAULT_TOOL_NAME, DEFAULT_LOGIN_HINT);
        defer adapter.deinit();

        _ = try adapter.encode(arena, .{ .start = .{ .cwd = "/repo" } });
        _ = try adapter.decode(
            arena,
            "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":1," ++
                "\"agentInfo\":{\"name\":\"Antigravity ACP Server\",\"version\":\"1.5.30\"}}}",
        );
        _ = try adapter.decode(
            arena,
            "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"sessionId\":\"s1\"}}",
        );
        _ = try adapter.encode(arena, .{ .prompt = .{ .blocks = &.{.{ .text = "hi" }} } });
        const prompt_id = adapter.next_id;

        var err_line: std.ArrayList(u8) = .empty;
        try err_line.print(
            arena,
            "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"error\":{{\"code\":-32603,\"message\":",
            .{prompt_id},
        );
        try wire.append_json_string(&err_line, arena, tc.msg);
        try err_line.appendSlice(arena, "}}");

        const out = try adapter.decode(arena, err_line.items);
        try testing.expectEqual(@as(usize, 2), out.events.len);
        try testing.expectEqual(wire.LimitStatus.rejected, out.events[0].limit.status);
        try testing.expectEqual(tc.want_resets_at, out.events[0].limit.resets_at);
        try testing.expect(std.mem.indexOf(u8, out.events[0].limit.text, tc.want_substr) != null);
        try testing.expectEqual(wire.TurnStop.@"error", out.events[1].turn_end.stop);
    }
}
test "wire_acp: inline media budget exceeded opens a fresh session and surfaces clear error" {
    var adapter = try AcpAdapter.init(testing.allocator, DEFAULT_TOOL_NAME, DEFAULT_LOGIN_HINT);
    defer adapter.deinit();

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    _ = try adapter.encode(arena, .{ .start = .{ .cwd = "/repo" } });
    _ = try adapter.decode(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":1," ++
            "\"agentInfo\":{\"name\":\"Antigravity ACP Server\",\"version\":\"1.5.31\"}}}",
    );
    _ = try adapter.decode(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"sessionId\":\"s-media-old\"}}",
    );

    _ = try adapter.encode(
        arena,
        .{ .prompt = .{ .blocks = &.{.{ .text = "inspect next image" }} } },
    );
    const prompt_id = adapter.next_id;

    const out = try adapter.decode(
        arena,
        try std.fmt.allocPrint(
            arena,
            "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"error\":{{\"code\":-32603," ++
                "\"message\":\"agent executor error: resolving message[47] media: " ++
                "mediaresolve: request inline media budget exceeded: exceeds 25165824 bytes\"}}}}",
            .{prompt_id},
        ),
    );
    try testing.expectEqual(@as(usize, 1), out.lines.len);
    try testing.expect(std.mem.indexOf(u8, out.lines[0], "\"method\":\"session/new\"") != null);
    try testing.expectEqual(@as(usize, 1), out.events.len);
    try testing.expectEqual(wire.TurnStop.@"error", out.events[0].turn_end.stop);
    try testing.expectEqualStrings(INLINE_MEDIA_BUDGET_ERROR, out.events[0].turn_end.message);
    try testing.expectEqualStrings("", adapter.session_id);

    // The replacement session/new completes and the thread can continue in the new session.
    const fresh_id = adapter.next_id;
    const ready_out = try adapter.decode(
        arena,
        try std.fmt.allocPrint(
            arena,
            "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"sessionId\":\"s-media-new\"}}}}",
            .{fresh_id},
        ),
    );
    try testing.expectEqual(@as(usize, 1), ready_out.events.len);
    try testing.expectEqualStrings("s-media-new", ready_out.events[0].ready.session_id);
}
test "wire_acp: config_option_update learns thinking levels and keeps desired level" {
    var adapter = try AcpAdapter.init(testing.allocator, DEFAULT_TOOL_NAME, DEFAULT_LOGIN_HINT);
    defer adapter.deinit();

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    _ = try adapter.encode(arena, .{ .start = .{ .cwd = "/repo", .level = "high" } });
    _ = try adapter.decode(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":1," ++
            "\"agentInfo\":{\"name\":\"Antigravity ACP Server\",\"version\":\"1.5.31\"}}}",
    );
    _ = try adapter.decode(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"sessionId\":\"s1\"}}",
    );

    // Live config_option_update arrives for a model not yet probed at session start.
    const upd_out = try adapter.decode(
        arena,
        "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"s1\"," ++
            "\"update\":{\"sessionUpdate\":\"config_option_update\",\"configOptions\":[" ++
            "{\"id\":\"model\",\"currentValue\":\"gemini-4-hydrogen\",\"options\":[" ++
            "{\"value\":\"gemini-4-hydrogen\",\"name\":\"Gemini 4 Hydrogen\"}]}," ++
            "{\"id\":\"thought_level\",\"currentValue\":\"high\",\"options\":[" ++
            "{\"value\":\"low\",\"name\":\"Low\"},{\"value\":\"medium\",\"name\":\"Medium\"}," ++
            "{\"value\":\"high\",\"name\":\"High\"},{\"value\":\"xhigh\",\"name\":\"Extra\"}]}]}}}",
    );
    try testing.expectEqual(@as(usize, 0), upd_out.events.len);
    try testing.expectEqualStrings("gemini-4-hydrogen", adapter.current_model);
    try testing.expectEqualStrings("thought_level", adapter.level_config);
    try testing.expectEqualStrings("high", adapter.current_level);
    try testing.expectEqualStrings("high", adapter.desired_level);
    try testing.expectEqual(@as(usize, 4), adapter.saved_levels.items.len);
    try testing.expectEqualStrings("xhigh", adapter.saved_levels.items[3]);
}

test "wire_acp: steer left open after reply while command runs settles once steer completes" {
    var adapter = try AcpAdapter.init(testing.allocator, DEFAULT_TOOL_NAME, DEFAULT_LOGIN_HINT);
    defer adapter.deinit();

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    _ = try adapter.encode(arena, .{ .start = .{ .cwd = "/repo" } });
    _ = try adapter.decode(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":1," ++
            "\"agentCapabilities\":{\"_meta\":{\"antigravity\":" ++
            "{\"systemPrompt\":{\"append\":true}}}}," ++
            "\"agentInfo\":{\"name\":\"Antigravity ACP Server\",\"version\":\"1.5.31\"}}}",
    );
    _ = try adapter.decode(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"sessionId\":\"s1\"}}",
    );

    _ = try adapter.encode(arena, .{ .prompt = .{ .blocks = &.{.{ .text = "run build" }} } });
    const prompt_id = adapter.next_id;
    _ = try adapter.decode(
        arena,
        "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"s1\"," ++
            "\"update\":{\"sessionUpdate\":\"tool_call\",\"toolCallId\":\"cmd1\"," ++
            "\"name\":\"mcp_ymir_codemode\",\"status\":\"in_progress\"}}}",
    );
    _ = try adapter.encode(arena, .{ .steer = .{ .blocks = &.{.{ .text = "status?" }} } });
    const steer_id = adapter.next_id;

    // Main prompt settles while the command tool is still running and steer remains open.
    const main_out = try adapter.decode(
        arena,
        try std.fmt.allocPrint(
            arena,
            "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"stopReason\":\"end_turn\"}}}}",
            .{prompt_id},
        ),
    );
    try testing.expectEqual(@as(usize, 0), main_out.events.len);
    try testing.expect(adapter.open_tools.contains("cmd1"));

    // Agent answers the steer in one reply while the command continues running.
    const reply_out = try adapter.decode(
        arena,
        "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"s1\"," ++
            "\"update\":{\"sessionUpdate\":\"agent_message_chunk\"," ++
            "\"content\":{\"type\":\"text\",\"text\":\"Still building.\"}}}}",
    );
    try testing.expectEqual(@as(usize, 1), reply_out.events.len);
    try testing.expectEqualStrings("Still building.", reply_out.events[0].text_delta);
    try testing.expect(adapter.has_pending_prompt());

    // Tool finishes, then the open steer settles and emits turn_end.
    const tool_done = try adapter.decode(
        arena,
        "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"s1\"," ++
            "\"update\":{\"sessionUpdate\":\"tool_call_update\",\"toolCallId\":\"cmd1\"," ++
            "\"status\":\"completed\",\"content\":[{\"type\":\"content\"," ++
            "\"content\":{\"type\":\"text\",\"text\":\"ok\"}}]}}}",
    );
    try testing.expectEqual(@as(usize, 1), tool_done.events.len);
    try testing.expectEqualStrings("ok", tool_done.events[0].tool_end.text);

    const steer_done = try adapter.decode(
        arena,
        try std.fmt.allocPrint(
            arena,
            "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"stopReason\":\"end_turn\"}}}}",
            .{steer_id},
        ),
    );
    try testing.expectEqual(@as(usize, 1), steer_done.events.len);
    try testing.expectEqual(wire.TurnStop.end_turn, steer_done.events[0].turn_end.stop);
    try testing.expectEqual(@as(usize, 0), adapter.open_tools.count());
}

test "wire_acp: repeated STREAM_IDLE_TIMEOUT with inline media warns then rolls over" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var adapter = try AcpAdapter.init(gpa, "", "");
    defer adapter.deinit();

    _ = try adapter.encode(arena, .{ .start = .{ .cwd = "/tmp" } });
    _ = try adapter.decode(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":1}}",
    );
    _ = try adapter.decode(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"sessionId\":\"sess-media\"}}",
    );

    // Send an image block well below 24 MiB.
    const p1 = try adapter.encode(arena, .{
        .prompt = .{ .blocks = &.{
            .{ .text = "inspect screenshot" },
            .{ .image = .{ .media_type = "image/png", .data = "AAAA1111BBBB2222" } },
        } },
    });
    try testing.expectEqual(@as(usize, 1), p1.lines.len);
    try testing.expectEqual(@as(usize, 16), adapter.accumulated_inline_media_bytes());

    // 1st STREAM_IDLE_TIMEOUT: emits proactive warning + normal turn error.
    const stall1 = try adapter.decode(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"error\":{\"code\":-32603," ++
            "\"message\":\"STREAM_IDLE_TIMEOUT while reading stream\"}}",
    );
    try testing.expectEqual(@as(u32, 1), adapter.stream_idle_stall_count());
    try testing.expectEqual(@as(usize, 0), stall1.lines.len);
    try testing.expectEqual(@as(usize, 2), stall1.events.len);
    try testing.expectEqualStrings(STREAM_IDLE_MEDIA_WARN_ERROR, stall1.events[0].err.message);
    try testing.expectEqual(wire.TurnStop.@"error", stall1.events[1].turn_end.stop);

    // A successful prompt resets the consecutive stall counter so unrelated stalls do not rollover.
    _ = try adapter.encode(arena, .{
        .prompt = .{ .blocks = &.{.{ .text = "healthy turn" }} },
    });
    const ok_turn = try adapter.decode(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":4,\"result\":{\"stopReason\":\"end_turn\"}}",
    );
    try testing.expectEqual(@as(u32, 0), adapter.stream_idle_stall_count());
    try testing.expectEqual(@as(usize, 1), ok_turn.events.len);
    try testing.expectEqual(wire.TurnStop.end_turn, ok_turn.events[0].turn_end.stop);

    // Even once tracked base64 inline media reaches >= 24 MiB, consecutive STREAM_IDLE_TIMEOUT
    // stalls still warn on the 1st stall and roll over on the 2nd stall.
    adapter.inline_media_bytes = 25 * 1024 * 1024;
    _ = try adapter.encode(arena, .{
        .prompt = .{ .blocks = &.{.{ .text = "retry 1" }} },
    });
    const stall2 = try adapter.decode(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":5,\"error\":{\"code\":-32603," ++
            "\"message\":\"STREAM_IDLE_TIMEOUT while reading stream\"}}",
    );
    try testing.expectEqual(@as(u32, 1), adapter.stream_idle_stall_count());
    try testing.expectEqual(@as(usize, 0), stall2.lines.len);
    try testing.expectEqual(@as(usize, 2), stall2.events.len);
    try testing.expectEqualStrings(STREAM_IDLE_MEDIA_WARN_ERROR, stall2.events[0].err.message);

    // 2nd consecutive STREAM_IDLE_TIMEOUT: triggers proactive rollover to a fresh session/new.
    _ = try adapter.encode(arena, .{
        .prompt = .{ .blocks = &.{.{ .text = "retry 2" }} },
    });
    const stall3 = try adapter.decode(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":6,\"error\":{\"code\":-32603," ++
            "\"message\":\"STREAM_IDLE_TIMEOUT again\"}}",
    );
    try testing.expectEqual(@as(u32, 0), adapter.stream_idle_stall_count());
    try testing.expectEqual(@as(usize, 0), adapter.accumulated_inline_media_bytes());
    try testing.expectEqual(@as(usize, 1), stall3.lines.len);
    try testing.expect(std.mem.indexOf(u8, stall3.lines[0], "\"method\":\"session/new\"") != null);
    try testing.expectEqual(@as(usize, 1), stall3.events.len);
    try testing.expectEqualStrings(
        STREAM_IDLE_MEDIA_ROLLOVER_ERROR,
        stall3.events[0].turn_end.message,
    );
}

test "wire_acp: session/resume negotiates capability and falls back cleanly to session/new" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // 1. Server advertises sessionCapabilities.resume and accepts session/resume.
    {
        var adapter = try AcpAdapter.init(gpa, "", "");
        defer adapter.deinit();
        _ = try adapter.encode(arena, .{
            .start = .{ .cwd = "/tmp", .@"resume" = "conv-prev-1" },
        });
        const init_out = try adapter.decode(
            arena,
            "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":1," ++
                "\"agentCapabilities\":{\"sessionCapabilities\":{\"resume\":{}}}}}",
        );
        try testing.expect(adapter.supports_resume());
        try testing.expectEqual(@as(usize, 1), init_out.lines.len);
        try testing.expect(
            std.mem.indexOf(u8, init_out.lines[0], "\"method\":\"session/resume\"") != null,
        );
        try testing.expect(
            std.mem.indexOf(u8, init_out.lines[0], "\"sessionId\":\"conv-prev-1\"") != null,
        );
        const resumed = try adapter.decode(
            arena,
            "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{}}",
        );
        try testing.expectEqual(@as(usize, 1), resumed.events.len);
        try testing.expectEqualStrings("conv-prev-1", resumed.events[0].ready.session_id);
    }

    // 2. Server rejects session/resume (-32002): falls back transparently to session/new.
    {
        var adapter = try AcpAdapter.init(gpa, "", "");
        defer adapter.deinit();
        _ = try adapter.encode(arena, .{
            .start = .{ .cwd = "/tmp", .@"resume" = "conv-stale-2" },
        });
        _ = try adapter.decode(
            arena,
            "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":1," ++
                "\"agentCapabilities\":{\"sessionCapabilities\":{\"resume\":true}}}}",
        );
        const fb = try adapter.decode(
            arena,
            "{\"jsonrpc\":\"2.0\",\"id\":2,\"error\":{\"code\":-32002,\"message\":\"not found\"}}",
        );
        try testing.expectEqual(@as(usize, 0), fb.events.len);
        try testing.expectEqual(@as(usize, 1), fb.lines.len);
        try testing.expect(
            std.mem.indexOf(u8, fb.lines[0], "\"method\":\"session/new\"") != null,
        );
        const ready = try adapter.decode(
            arena,
            "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"sessionId\":\"conv-fresh-3\"}}",
        );
        try testing.expectEqual(@as(usize, 1), ready.events.len);
        try testing.expectEqualStrings("conv-fresh-3", ready.events[0].ready.session_id);
    }
}

test "wire_acp: agy 1.5.26+ emits eagerMcpServers on session/new and session/resume with cwd" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // 1. agy 1.5.26+ with rules_block emits both systemPrompt.append and eagerMcpServers.
    {
        var adapter = try AcpAdapter.init(gpa, "", "");
        defer adapter.deinit();
        _ = try adapter.encode(arena, .{
            .start = .{ .cwd = "/repo/wt-2", .rules_block = "[rules]", .@"resume" = "conv-9" },
        });
        const init_out = try adapter.decode(
            arena,
            "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":1," ++
                "\"agentCapabilities\":{\"sessionCapabilities\":{\"resume\":true}," ++
                "\"_meta\":{\"antigravity\":{\"systemPrompt\":{\"append\":true}}}}," ++
                "\"agentInfo\":{\"name\":\"Antigravity ACP Server\",\"version\":\"1.6.1\"}}}",
        );
        try testing.expectEqual(@as(usize, 1), init_out.lines.len);
        try testing.expect(
            std.mem.indexOf(u8, init_out.lines[0], "\"method\":\"session/resume\"") != null,
        );
        try testing.expect(
            std.mem.indexOf(u8, init_out.lines[0], "\"cwd\":\"/repo/wt-2\"") != null,
        );
        try testing.expect(
            std.mem.indexOf(
                u8,
                init_out.lines[0],
                "\"_meta\":{\"antigravity\":{\"systemPrompt\":{\"append\":\"[rules]\"}," ++
                    "\"eagerMcpServers\":[\"ymir\"]}}",
            ) != null,
        );
    }

    // 2. agy 1.5.26+ without rules_block still emits eagerMcpServers on session/new.
    {
        var adapter = try AcpAdapter.init(gpa, "", "");
        defer adapter.deinit();
        _ = try adapter.encode(arena, .{ .start = .{ .cwd = "/repo" } });
        const init_out = try adapter.decode(
            arena,
            "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":1," ++
                "\"agentInfo\":{\"name\":\"Antigravity ACP Server\",\"version\":\"1.5.26\"}}}",
        );
        try testing.expectEqual(@as(usize, 1), init_out.lines.len);
        try testing.expect(
            std.mem.indexOf(
                u8,
                init_out.lines[0],
                "\"_meta\":{\"antigravity\":{\"eagerMcpServers\":[\"ymir\"]}}",
            ) != null,
        );
    }

    // 3. agy 1.5.20 omits eagerMcpServers.
    {
        var adapter = try AcpAdapter.init(gpa, "", "");
        defer adapter.deinit();
        _ = try adapter.encode(arena, .{ .start = .{ .cwd = "/repo" } });
        const init_out = try adapter.decode(
            arena,
            "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":1," ++
                "\"agentInfo\":{\"name\":\"Antigravity ACP Server\",\"version\":\"1.5.20\"}}}",
        );
        try testing.expectEqual(@as(usize, 1), init_out.lines.len);
        try testing.expect(std.mem.indexOf(u8, init_out.lines[0], "eagerMcpServers") == null);
    }
}

test "wire_acp: serialize session/cancel while a prompt is in flight" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var adapter = try AcpAdapter.init(gpa, "", "");
    defer adapter.deinit();
    _ = try adapter.encode(arena, .{ .start = .{ .cwd = "/repo" } });
    _ = try adapter.decode(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":1}}",
    );
    _ = try adapter.decode(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"sessionId\":\"sess-c1\"}}",
    );
    _ = try adapter.encode(arena, .{ .prompt = .{ .blocks = &.{.{ .text = "work" }} } });
    const prompt_id = adapter.next_id;

    // First cancel emits session/cancel; a second cancel while still in flight is deduplicated.
    const c1 = try adapter.encode(arena, .cancel);
    try testing.expectEqual(@as(usize, 1), c1.lines.len);
    const c2 = try adapter.encode(arena, .cancel);
    try testing.expectEqual(@as(usize, 0), c2.lines.len);

    // Once the cancelled prompt settles, a later prompt can be cancelled normally again.
    _ = try adapter.decode(
        arena,
        try std.fmt.allocPrint(
            arena,
            "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"stopReason\":\"cancelled\"}}}}",
            .{prompt_id},
        ),
    );
    _ = try adapter.encode(arena, .{ .prompt = .{ .blocks = &.{.{ .text = "next" }} } });
    const c3 = try adapter.encode(arena, .cancel);
    try testing.expectEqual(@as(usize, 1), c3.lines.len);
}

test "wire_acp: tool_call_update with MCP image blocks keeps text intact without corrupting JSON" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const line =
        "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"s1\"," ++
        "\"update\":{\"sessionUpdate\":\"tool_call_update\",\"toolCallId\":\"tc-img-1\"," ++
        "\"status\":\"completed\",\"content\":[" ++
        "{\"type\":\"content\",\"content\":{\"type\":\"text\",\"text\":\"Attached images (in order): [1] REF\"}}," ++
        "{\"type\":\"content\",\"content\":{\"type\":\"image\",\"data\":\"iVBORw0KGgo=\",\"mimeType\":\"image/png\"}}" ++
        "]}}}";
    const parsed = try std.json.parseFromSlice(std.json.Value, arena, line, .{});
    const upd = wire.json_field(wire.json_field(parsed.value, "params").?, "update").?;
    const txt = try extract_acp_tool_result(arena, upd);
    try testing.expectEqualStrings("Attached images (in order): [1] REF", txt);
}
