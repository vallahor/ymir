//! Standalone ephemeral ACP JSON-RPC 2.0 stdio server (`ymir-server acp`).
//!
//! Reads newline-delimited ACP JSON-RPC 2.0 messages from `stdin` and writes responses,
//! notifications, and outbound permission requests to `stdout`, with zero `--host` daemon
//! dependency. Each session spawns an ephemeral `ymir-server --run` child over pipes and
//! reaps every spawned child before exiting cleanly on `stdin` EOF.
//!
//! Structure:
//! - Pure protocol translation (`AcpTranslator`): zero I/O, explicit allocator, closed-set enums.
//! - Thin stdio/process bridge (`AcpServer` + `run`): manages `stdin`/`stdout` framing,
//!   ephemeral runner child lifecycles, and multiplexed turn pumping.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const build_options = @import("build_options");
const Runner = @import("runner.zig");
const wire = @import("../backend/wire.zig");
const frame = @import("../wire/frame.zig");
const protocol = @import("../wire/protocol.zig");
const settings_table = @import("../settings/table.zig");
const lifeline = @import("../platform/lifeline.zig");
const paths = @import("../platform/paths.zig");
const project_module = @import("../platform/project.zig");
const store = @import("../store/store.zig");

const IS_WINDOWS = builtin.os.tag == .windows;
const c = std.c;

pub const USAGE =
    \\usage: ymir-server acp [--state DIR] [--backend ymir|fake]
    \\
;

pub const ACP_PROTOCOL_VERSION: u32 = 1;
pub const JSONRPC_PARSE_ERROR: i64 = -32700;
pub const JSONRPC_INVALID_REQUEST: i64 = -32600;
pub const JSONRPC_METHOD_NOT_FOUND: i64 = -32601;
pub const JSONRPC_INVALID_PARAMS: i64 = -32602;
pub const JSONRPC_INTERNAL_ERROR: i64 = -32603;

const REPLAY_PAGE_LIMIT: u32 = 200;
const REPLAY_PAGES_MAX: usize = 32;
const READY_TIMEOUT_MS: i32 = 30_000;
const SYNC_REPLY_TIMEOUT_MS: i32 = 30_000;
const CHILD_SHUTDOWN_POLL_MS: i32 = 1_500;
const SESSION_ID_BYTES: usize = 8;

/// Closed set of CLI flags accepted by `ymir-server acp`.
pub const CliFlag = enum {
    @"--state",
    @"--backend",
    @"--help",
    @"-h",
};

/// Closed set of runner backends supported by `ymir-server acp`.
pub const BackendArg = enum {
    ymir,
    fake,
};

pub const CliArgs = struct {
    state_dir: []const u8 = "",
    backend: BackendArg = .ymir,
    help: bool = false,
};

/// Parses `ymir-server acp` CLI arguments. Returns null on unknown flag or missing value.
pub fn parse_args(args: []const []const u8) ?CliArgs {
    var out: CliArgs = .{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const flag = std.meta.stringToEnum(CliFlag, args[i]) orelse return null;
        switch (flag) {
            .@"--help", .@"-h" => {
                out.help = true;
                return out;
            },
            .@"--state" => {
                i += 1;
                if (i >= args.len or args[i].len == 0) return null;
                out.state_dir = args[i];
            },
            .@"--backend" => {
                i += 1;
                if (i >= args.len or args[i].len == 0) return null;
                out.backend = std.meta.stringToEnum(BackendArg, args[i]) orelse return null;
            },
        }
    }
    return out;
}

/// Closed set of incoming ACP JSON-RPC 2.0 methods handled by the server.
pub const AcpMethod = enum {
    initialize,
    @"session/new",
    @"session/load",
    @"session/prompt",
    @"session/cancel",
    @"session/set_config_option",
    @"session/set_model",
};

/// Closed set of ACP `sessionUpdate` discriminators emitted by this server.
pub const SessionUpdateKind = enum {
    user_message_chunk,
    agent_message_chunk,
    agent_thought_chunk,
    tool_call,
    tool_call_update,
    usage_update,
    config_option_update,
};

/// Closed set of ACP `session/prompt` `stopReason` values.
pub const StopReason = enum {
    end_turn,
    cancelled,
    max_tokens,
    refusal,
};

/// Closed set of ACP permission response `outcome.outcome` values.
pub const PermissionOutcomeKind = enum {
    selected,
    cancelled,
};

/// Closed set of ACP permission `optionId` / `kind` values offered to clients.
pub const PermissionOptionId = enum {
    allow_once,
    allow_always,
    reject_once,
    reject_always,
};

/// Closed set of ACP `configOptions[].id` identifiers supported by this server.
pub const ConfigOptionId = enum {
    model,
    thought_level,
    thinking_level,

    /// Maps an ACP config option id to the Ymir setting key name.
    pub fn ymir_setting_key(self: ConfigOptionId) []const u8 {
        return switch (self) {
            .model => "model",
            .thought_level, .thinking_level => "thinking",
        };
    }
};

/// Closed set of ACP tool call statuses.
pub const ToolStatus = enum {
    pending,
    in_progress,
    completed,
    failed,
};

/// Closed set of ACP prompt content block types.
const PromptBlockType = enum {
    text,
};

/// Closed set of incoming Ymir runner JSON-RPC methods/notifications.
const RunnerMethod = enum {
    @"runner/ready",
    event,
    @"request/approval",
    @"request/dialog",
};

/// Closed set of Ymir event types translated by the ACP server
/// (includes `usage` for direct usage events).
const RunnerEventKind = enum {
    @"item.started",
    @"item.delta",
    @"item.updated",
    @"item.completed",
    @"turn.completed",
    @"stats.updated",
    @"request.opened",
    @"request.resolved",
    usage,
};

/// Closed set of Ymir settings keys tracked in configOptions.
const TrackedSettingKey = enum {
    model,
    thinking,
};

/// Closed set of fallback delta fields when `item.delta` arrives without a prior `item.started`.
const DeltaField = enum {
    reasoning,
    thought,
    args,
};

pub const ModelChoice = struct {
    id: []u8,
    name: []u8,
};

pub const SessionNewReq = struct {
    rpc_id_raw: []const u8,
    cwd: []const u8,
};

pub const SessionLoadReq = struct {
    rpc_id_raw: []const u8,
    session_id: []const u8,
    cwd: []const u8,
};

pub const SessionPromptReq = struct {
    rpc_id_raw: []const u8,
    session_id: []const u8,
    prompt_text: []const u8,
    runner_rpc_id: u64,
    runner_line: []const u8,
};

pub const SessionCancelReq = struct {
    session_id: []const u8,
    runner_rpc_id: u64,
    runner_line: []const u8,
};

pub const SetConfigReq = struct {
    rpc_id_raw: []const u8,
    session_id: []const u8,
    config_id: ConfigOptionId,
    value: []const u8,
    runner_rpc_id: u64,
    runner_line: []const u8,
};

pub const PermissionReplyReq = struct {
    session_id: []const u8,
    runner_rpc_id: u64,
    runner_line: []const u8,
};

/// Result of parsing one incoming ACP JSON-RPC line from the client.
pub const AcpAction = union(enum) {
    none,
    reply_client: []const u8,
    session_new: SessionNewReq,
    session_load: SessionLoadReq,
    session_prompt: SessionPromptReq,
    session_cancel: SessionCancelReq,
    set_config: SetConfigReq,
    permission_reply: PermissionReplyReq,
};

/// Result of translating one line from a Ymir runner child.
pub const RunnerOutput = struct {
    acp_lines: []const []const u8 = &.{},
    runner_ready: bool = false,
    prompt_done: bool = false,
    reply_id: ?u64 = null,
    reply_result_json: []const u8 = "",
    reply_error_msg: []const u8 = "",
};

const TrackedItem = struct {
    kind: protocol.ItemKind,
    emitted_delta: bool = false,
    tool_started: bool = false,
};

const PendingPermission = struct {
    acp_rpc_id: u64,
    session_id: []u8,
    ymir_request_id: []u8,
    is_dialog: bool,

    fn deinit(self: *PendingPermission, gpa: Allocator) void {
        gpa.free(self.session_id);
        gpa.free(self.ymir_request_id);
    }
};

/// Pure, zero-I/O ACP <-> Ymir runner protocol translator and state machine.
pub const AcpTranslator = struct {
    gpa: Allocator,
    agent_version: []const u8,
    next_runner_rpc_id: u64 = 0,
    next_acp_rpc_id: u64 = 0,

    // Active prompt state (single active turn per prompt call).
    active_prompt_id_raw: []u8 = &.{},
    active_prompt_session: []u8 = &.{},
    active_turn_start_rpc_id: u64 = 0,
    active_prompt_cancelled: bool = false,
    last_failure_text: []u8 = &.{},

    // Per-turn item kind tracking so `item.delta` knows which update kind to emit.
    items: std.hash_map.String(TrackedItem) = .empty,

    // Open outbound `session/request_permission` calls keyed by ACP numeric id.
    pending_permissions: std.hash_map.Auto(u64, PendingPermission) = .empty,

    // Cached config options for the current/latest session.
    current_model: []u8 = &.{},
    current_thinking: []u8 = &.{},
    models: std.ArrayList(ModelChoice) = .empty,

    pub fn init(gpa: Allocator, agent_version: []const u8) AcpTranslator {
        return .{
            .gpa = gpa,
            .agent_version = if (agent_version.len > 0) agent_version else build_options.version,
        };
    }

    pub fn deinit(self: *AcpTranslator) void {
        self.clear_active_prompt();
        self.clear_permissions();
        self.pending_permissions.deinit(self.gpa);
        self.items.deinit(self.gpa);
        free_slice(self.gpa, &self.current_model);
        free_slice(self.gpa, &self.current_thinking);
        self.clear_models();
        self.models.deinit(self.gpa);
        self.* = undefined;
    }

    pub fn alloc_runner_rpc_id(self: *AcpTranslator) u64 {
        self.next_runner_rpc_id += 1;
        return self.next_runner_rpc_id;
    }

    pub fn is_prompt_active(self: *const AcpTranslator) bool {
        return self.active_prompt_id_raw.len > 0;
    }

    /// Marks a prompt as active for `session_id` with original client `rpc_id_raw`.
    pub fn begin_prompt(
        self: *AcpTranslator,
        rpc_id_raw: []const u8,
        session_id: []const u8,
        turn_start_rpc_id: u64,
    ) Allocator.Error!void {
        self.clear_active_prompt();
        try set_owned(self.gpa, &self.active_prompt_id_raw, rpc_id_raw);
        try set_owned(self.gpa, &self.active_prompt_session, session_id);
        self.active_turn_start_rpc_id = turn_start_rpc_id;
        self.active_prompt_cancelled = false;
    }

    pub fn mark_prompt_cancelled(self: *AcpTranslator, session_id: []const u8) void {
        if (self.active_prompt_id_raw.len > 0 and
            std.mem.eql(u8, self.active_prompt_session, session_id))
        {
            self.active_prompt_cancelled = true;
        }
    }

    pub fn clear_active_prompt(self: *AcpTranslator) void {
        free_slice(self.gpa, &self.active_prompt_id_raw);
        free_slice(self.gpa, &self.active_prompt_session);
        free_slice(self.gpa, &self.last_failure_text);
        self.active_turn_start_rpc_id = 0;
        self.active_prompt_cancelled = false;
        self.clear_items();
    }

    /// Translates one incoming ACP JSON-RPC line from the client (`stdin`).
    pub fn handle_acp_line(
        self: *AcpTranslator,
        arena: Allocator,
        line: []const u8,
    ) Allocator.Error!AcpAction {
        const trimmed = std.mem.trim(u8, line, " \t\r\n");
        if (trimmed.len == 0) return .none;

        var parsed = std.json.parseFromSlice(std.json.Value, arena, trimmed, .{}) catch {
            return .{ .reply_client = try format_error(
                arena,
                "null",
                JSONRPC_PARSE_ERROR,
                "Parse error",
            ) };
        };
        defer parsed.deinit();
        const root = parsed.value;
        if (root != .object) {
            return .{ .reply_client = try format_error(
                arena,
                "null",
                JSONRPC_INVALID_REQUEST,
                "Invalid Request: expected JSON object",
            ) };
        }

        const id_val = wire.json_field(root, "id");
        const id_raw: []const u8 = if (id_val) |iv|
            try format_raw_id(arena, iv)
        else
            "";
        const method_field = wire.json_field(root, "method");

        // JSON-RPC reply to an outbound server request (e.g. `session/request_permission`).
        if (method_field == null) {
            if (id_val) |iv| {
                return self.handle_client_reply(arena, root, iv);
            }
            return .{ .reply_client = try format_error(
                arena,
                "null",
                JSONRPC_INVALID_REQUEST,
                "Invalid Request: missing method or id",
            ) };
        }

        if (method_field.? != .string or method_field.?.string.len == 0) {
            return .{ .reply_client = try format_error(
                arena,
                if (id_raw.len > 0) id_raw else "null",
                JSONRPC_INVALID_REQUEST,
                "Invalid Request: method must be a non-empty string",
            ) };
        }
        const method_str = method_field.?.string;
        const is_notification = (id_val == null);

        const method = std.meta.stringToEnum(AcpMethod, method_str) orelse {
            if (is_notification) return .none;
            const msg = try std.fmt.allocPrint(arena, "Method not found: {s}", .{method_str});
            return .{ .reply_client = try format_error(
                arena,
                id_raw,
                JSONRPC_METHOD_NOT_FOUND,
                msg,
            ) };
        };

        const params = wire.json_field(root, "params");

        switch (method) {
            .initialize => {
                if (is_notification) return .none;
                return .{ .reply_client = try self.format_initialize_result(arena, id_raw) };
            },
            .@"session/new" => {
                if (is_notification) return .none;
                const cwd = wire.json_str(params, "cwd");
                if (cwd.len == 0) {
                    return .{ .reply_client = try format_error(
                        arena,
                        id_raw,
                        JSONRPC_INVALID_PARAMS,
                        "Invalid params: cwd is required",
                    ) };
                }
                return .{ .session_new = .{
                    .rpc_id_raw = id_raw,
                    .cwd = try arena.dupe(u8, cwd),
                } };
            },
            .@"session/load" => {
                if (is_notification) return .none;
                const session_id = wire.json_str(params, "sessionId");
                const cwd = wire.json_str(params, "cwd");
                if (session_id.len == 0 or !Runner.valid_session_id(session_id)) {
                    return .{ .reply_client = try format_error(
                        arena,
                        id_raw,
                        JSONRPC_INVALID_PARAMS,
                        "Invalid params: valid sessionId is required",
                    ) };
                }
                if (cwd.len == 0) {
                    return .{ .reply_client = try format_error(
                        arena,
                        id_raw,
                        JSONRPC_INVALID_PARAMS,
                        "Invalid params: cwd is required",
                    ) };
                }
                return .{ .session_load = .{
                    .rpc_id_raw = id_raw,
                    .session_id = try arena.dupe(u8, session_id),
                    .cwd = try arena.dupe(u8, cwd),
                } };
            },
            .@"session/prompt" => {
                if (is_notification) return .none;
                const session_id = wire.json_str(params, "sessionId");
                if (session_id.len == 0 or !Runner.valid_session_id(session_id)) {
                    return .{ .reply_client = try format_error(
                        arena,
                        id_raw,
                        JSONRPC_INVALID_PARAMS,
                        "Invalid params: valid sessionId is required",
                    ) };
                }
                const prompt_val = wire.json_field(params, "prompt") orelse {
                    return .{ .reply_client = try format_error(
                        arena,
                        id_raw,
                        JSONRPC_INVALID_PARAMS,
                        "Invalid params: prompt array is required",
                    ) };
                };
                if (prompt_val != .array) {
                    return .{ .reply_client = try format_error(
                        arena,
                        id_raw,
                        JSONRPC_INVALID_PARAMS,
                        "Invalid params: prompt must be an array",
                    ) };
                }
                const prompt_text = try extract_prompt_text(arena, prompt_val.array.items);
                const rpc_id = self.alloc_runner_rpc_id();
                const runner_line = try format_turn_start(arena, rpc_id, session_id, prompt_text);
                return .{ .session_prompt = .{
                    .rpc_id_raw = id_raw,
                    .session_id = try arena.dupe(u8, session_id),
                    .prompt_text = prompt_text,
                    .runner_rpc_id = rpc_id,
                    .runner_line = runner_line,
                } };
            },
            .@"session/cancel" => {
                const session_id = wire.json_str(params, "sessionId");
                if (session_id.len == 0) {
                    if (is_notification) return .none;
                    return .{ .reply_client = try format_error(
                        arena,
                        id_raw,
                        JSONRPC_INVALID_PARAMS,
                        "Invalid params: sessionId is required",
                    ) };
                }
                self.mark_prompt_cancelled(session_id);
                const rpc_id = self.alloc_runner_rpc_id();
                const runner_line = try format_turn_interrupt(arena, rpc_id, session_id);
                return .{ .session_cancel = .{
                    .session_id = try arena.dupe(u8, session_id),
                    .runner_rpc_id = rpc_id,
                    .runner_line = runner_line,
                } };
            },
            .@"session/set_config_option" => {
                if (is_notification) return .none;
                const session_id = wire.json_str(params, "sessionId");
                const config_str = wire.json_str(params, "configId");
                const value = wire.json_str(params, "value");
                if (session_id.len == 0 or config_str.len == 0 or value.len == 0) {
                    return .{ .reply_client = try format_error(
                        arena,
                        id_raw,
                        JSONRPC_INVALID_PARAMS,
                        "Invalid params: sessionId, configId, and value are required",
                    ) };
                }
                const config_id = std.meta.stringToEnum(ConfigOptionId, config_str) orelse {
                    return .{ .reply_client = try format_error(
                        arena,
                        id_raw,
                        JSONRPC_INVALID_PARAMS,
                        "Invalid params: unsupported configId",
                    ) };
                };
                const rpc_id = self.alloc_runner_rpc_id();
                const runner_line = try format_settings_write(
                    arena,
                    rpc_id,
                    session_id,
                    config_id.ymir_setting_key(),
                    value,
                );
                return .{ .set_config = .{
                    .rpc_id_raw = id_raw,
                    .session_id = try arena.dupe(u8, session_id),
                    .config_id = config_id,
                    .value = try arena.dupe(u8, value),
                    .runner_rpc_id = rpc_id,
                    .runner_line = runner_line,
                } };
            },
            .@"session/set_model" => {
                if (is_notification) return .none;
                const session_id = wire.json_str(params, "sessionId");
                const model_id_primary = wire.json_str(params, "modelId");
                const model_id = if (model_id_primary.len > 0)
                    model_id_primary
                else
                    wire.json_str(params, "model");
                if (session_id.len == 0 or model_id.len == 0) {
                    return .{ .reply_client = try format_error(
                        arena,
                        id_raw,
                        JSONRPC_INVALID_PARAMS,
                        "Invalid params: sessionId and modelId are required",
                    ) };
                }
                const rpc_id = self.alloc_runner_rpc_id();
                const runner_line = try format_settings_write(
                    arena,
                    rpc_id,
                    session_id,
                    ConfigOptionId.model.ymir_setting_key(),
                    model_id,
                );
                return .{ .set_config = .{
                    .rpc_id_raw = id_raw,
                    .session_id = try arena.dupe(u8, session_id),
                    .config_id = .model,
                    .value = try arena.dupe(u8, model_id),
                    .runner_rpc_id = rpc_id,
                    .runner_line = runner_line,
                } };
            },
        }
    }

    fn handle_client_reply(
        self: *AcpTranslator,
        arena: Allocator,
        root: std.json.Value,
        id_val: std.json.Value,
    ) Allocator.Error!AcpAction {
        const acp_id: u64 = switch (id_val) {
            .integer => |n| if (n >= 0) @intCast(n) else return .none,
            else => return .none,
        };
        const kv = self.pending_permissions.fetchRemove(acp_id) orelse return .none;
        var pending = kv.value;
        defer pending.deinit(self.gpa);

        const decision = decode_permission_reply(root, pending.is_dialog);
        const rpc_id = self.alloc_runner_rpc_id();
        const runner_line = try format_request_respond(
            arena,
            rpc_id,
            pending.session_id,
            pending.ymir_request_id,
            decision,
        );
        return .{ .permission_reply = .{
            .session_id = try arena.dupe(u8, pending.session_id),
            .runner_rpc_id = rpc_id,
            .runner_line = runner_line,
        } };
    }

    /// Translates one JSON-RPC line from a Ymir runner child into outbound ACP lines and signals.
    pub fn handle_runner_line(
        self: *AcpTranslator,
        arena: Allocator,
        session_id: []const u8,
        line: []const u8,
    ) Allocator.Error!RunnerOutput {
        const trimmed = std.mem.trim(u8, line, " \t\r\n");
        if (trimmed.len == 0) return .{};

        var parsed = std.json.parseFromSlice(std.json.Value, arena, trimmed, .{}) catch return .{};
        defer parsed.deinit();
        const root = parsed.value;
        if (root != .object) return .{};

        var acp_lines: std.ArrayList([]const u8) = .empty;
        const method_str = wire.json_str(root, "method");

        if (method_str.len == 0) {
            // JSON-RPC reply to a request we sent to the runner child.
            const id_val = wire.json_field(root, "id") orelse return .{};
            const reply_id: u64 = switch (id_val) {
                .integer => |n| if (n >= 0) @intCast(n) else return .{},
                else => return .{},
            };
            if (wire.json_field(root, "error")) |err_val| {
                const msg = wire.json_str(err_val, "message");
                const err_copy = try arena.dupe(u8, if (msg.len > 0) msg else "runner error");
                var prompt_done = false;
                if (self.active_prompt_id_raw.len > 0 and
                    reply_id == self.active_turn_start_rpc_id)
                {
                    const reply_line = try format_error(
                        arena,
                        self.active_prompt_id_raw,
                        JSONRPC_INTERNAL_ERROR,
                        err_copy,
                    );
                    try acp_lines.append(arena, reply_line);
                    self.clear_active_prompt();
                    prompt_done = true;
                }
                return .{
                    .acp_lines = acp_lines.items,
                    .prompt_done = prompt_done,
                    .reply_id = reply_id,
                    .reply_error_msg = err_copy,
                };
            }
            const res_json: []const u8 = if (wire.json_field(root, "result")) |res_val|
                try wire.stringify_json_value(arena, res_val)
            else
                "{}";
            return .{
                .reply_id = reply_id,
                .reply_result_json = res_json,
            };
        }

        const rmethod = std.meta.stringToEnum(RunnerMethod, method_str) orelse return .{};
        const params = wire.json_field(root, "params");

        switch (rmethod) {
            .@"runner/ready" => {
                return .{ .runner_ready = true };
            },
            .@"request/approval" => {
                try self.emit_permission_request(arena, session_id, params, false, &acp_lines);
                return .{ .acp_lines = acp_lines.items };
            },
            .@"request/dialog" => {
                if (is_approval_dialog(params)) {
                    try self.emit_permission_request(arena, session_id, params, true, &acp_lines);
                }
                return .{ .acp_lines = acp_lines.items };
            },
            .event => {
                const ev_session = wire.json_str(params, "session");
                const sid = if (ev_session.len > 0) ev_session else session_id;
                const type_str = wire.json_str(params, "type");
                const ev_kind = std.meta.stringToEnum(RunnerEventKind, type_str) orelse return .{};
                const data = wire.json_field(params, "data");
                var prompt_done = false;
                try self.translate_event(arena, sid, ev_kind, data, &acp_lines, &prompt_done);
                return .{
                    .acp_lines = acp_lines.items,
                    .prompt_done = prompt_done,
                };
            },
        }
    }

    fn translate_event(
        self: *AcpTranslator,
        arena: Allocator,
        session_id: []const u8,
        ev_kind: RunnerEventKind,
        data: ?std.json.Value,
        acp_lines: *std.ArrayList([]const u8),
        prompt_done: *bool,
    ) Allocator.Error!void {
        switch (ev_kind) {
            .@"item.started" => {
                const item = data orelse return;
                const item_id = wire.json_str(item, "id");
                const kind_str = wire.json_str(item, "kind");
                const kind = std.meta.stringToEnum(protocol.ItemKind, kind_str) orelse return;
                const inner = wire.json_field(item, "data");

                const prev = self.items.getPtr(item_id);
                switch (kind) {
                    .agent_message => {
                        try self.put_item(item_id, .{ .kind = .agent_message });
                        const txt = wire.json_str(inner, "text");
                        if (txt.len > 0) {
                            if (self.items.getPtr(item_id)) |entry| entry.emitted_delta = true;
                            try acp_lines.append(arena, try format_text_chunk_update(
                                arena,
                                session_id,
                                .agent_message_chunk,
                                txt,
                            ));
                        }
                    },
                    .reasoning => {
                        try self.put_item(item_id, .{ .kind = .reasoning });
                        const txt = wire.json_str(inner, "text");
                        if (txt.len > 0) {
                            if (self.items.getPtr(item_id)) |entry| entry.emitted_delta = true;
                            try acp_lines.append(arena, try format_text_chunk_update(
                                arena,
                                session_id,
                                .agent_thought_chunk,
                                txt,
                            ));
                        }
                    },
                    .tool_call => {
                        const tool_name = wire.json_str(inner, "tool");
                        const title = if (tool_name.len > 0) tool_name else "tool";
                        const pending = wire.json_bool(inner, "x-ymir/pending");
                        const status: ToolStatus = if (pending) .pending else .in_progress;
                        const args_val = wire.json_field(inner, "args");
                        if (prev != null and prev.?.tool_started) {
                            // Pending -> running transition for an already-announced tool call.
                            try acp_lines.append(
                                arena,
                                try format_tool_call_update(
                                    arena,
                                    session_id,
                                    item_id,
                                    status,
                                    "",
                                    "",
                                    null,
                                ),
                            );
                        } else {
                            try self.put_item(
                                item_id,
                                .{ .kind = .tool_call, .tool_started = true },
                            );
                            try acp_lines.append(
                                arena,
                                try format_tool_call_start(
                                    arena,
                                    session_id,
                                    item_id,
                                    title,
                                    tool_name,
                                    status,
                                    args_val,
                                ),
                            );
                        }
                    },
                    .command => {
                        const cmd = wire.json_str(inner, "command");
                        const title = if (cmd.len > 0) cmd else "command";
                        try self.put_item(item_id, .{ .kind = .command, .tool_started = true });
                        var raw_input: std.ArrayList(u8) = .empty;
                        try raw_input.appendSlice(arena, "{\"command\":");
                        try wire.append_json_string(&raw_input, arena, cmd);
                        try raw_input.append(arena, '}');
                        try acp_lines.append(
                            arena,
                            try format_tool_call_start_raw(
                                arena,
                                session_id,
                                item_id,
                                title,
                                "bash",
                                .in_progress,
                                raw_input.items,
                            ),
                        );
                    },
                    else => {},
                }
            },
            .@"item.delta" => {
                const item_id = wire.json_str(data, "item");
                const txt = wire.json_str(data, "text");
                if (item_id.len == 0 or txt.len == 0) return;
                const field = wire.json_str(data, "field");
                if (std.meta.stringToEnum(DeltaField, field)) |df| {
                    if (df == .args) return;
                }
                if (self.items.getPtr(item_id)) |entry| {
                    entry.emitted_delta = true;
                    switch (entry.kind) {
                        .agent_message => {
                            try acp_lines.append(arena, try format_text_chunk_update(
                                arena,
                                session_id,
                                .agent_message_chunk,
                                txt,
                            ));
                        },
                        .reasoning => {
                            try acp_lines.append(arena, try format_text_chunk_update(
                                arena,
                                session_id,
                                .agent_thought_chunk,
                                txt,
                            ));
                        },
                        .tool_call, .command => {
                            try acp_lines.append(
                                arena,
                                try format_tool_call_update(
                                    arena,
                                    session_id,
                                    item_id,
                                    .in_progress,
                                    "",
                                    txt,
                                    null,
                                ),
                            );
                        },
                        else => {},
                    }
                } else {
                    // Fallback when a delta arrives without a prior item.started.
                    const kind: SessionUpdateKind = if (std.meta.stringToEnum(
                        DeltaField,
                        field,
                    )) |df| switch (df) {
                        .reasoning, .thought => .agent_thought_chunk,
                        .args => return,
                    } else .agent_message_chunk;
                    try acp_lines.append(
                        arena,
                        try format_text_chunk_update(arena, session_id, kind, txt),
                    );
                }
            },
            .@"item.updated" => {
                const item_id = wire.json_str(data, "item");
                if (item_id.len == 0) return;
                const status_text = wire.json_str(data, "status_text");
                if (self.items.get(item_id)) |entry| {
                    if (entry.kind == .tool_call or entry.kind == .command) {
                        try acp_lines.append(
                            arena,
                            try format_tool_call_update(
                                arena,
                                session_id,
                                item_id,
                                .in_progress,
                                status_text,
                                "",
                                null,
                            ),
                        );
                    }
                }
            },
            .@"item.completed" => {
                const item = data orelse return;
                const item_id = wire.json_str(item, "id");
                const kind_str = wire.json_str(item, "kind");
                const kind = std.meta.stringToEnum(protocol.ItemKind, kind_str) orelse return;
                const status_str = wire.json_str(item, "status");
                const item_status = std.meta.stringToEnum(
                    protocol.ItemStatus,
                    status_str,
                ) orelse .completed;
                const inner = wire.json_field(item, "data");

                const tracked = self.remove_item(item_id);
                const had_delta = if (tracked) |t| t.emitted_delta else false;

                switch (kind) {
                    .agent_message => {
                        const txt = wire.json_str(inner, "text");
                        if (!had_delta and txt.len > 0) {
                            try acp_lines.append(arena, try format_text_chunk_update(
                                arena,
                                session_id,
                                .agent_message_chunk,
                                txt,
                            ));
                        }
                        if (item_status == .failed) {
                            const err_txt = wire.json_str(inner, "x-ymir/error");
                            if (err_txt.len > 0) {
                                try set_owned(self.gpa, &self.last_failure_text, err_txt);
                            }
                        }
                    },
                    .reasoning => {
                        const txt = wire.json_str(inner, "text");
                        if (!had_delta and txt.len > 0) {
                            try acp_lines.append(arena, try format_text_chunk_update(
                                arena,
                                session_id,
                                .agent_thought_chunk,
                                txt,
                            ));
                        }
                    },
                    .tool_call => {
                        const tool_status: ToolStatus = if (item_status == .failed)
                            .failed
                        else
                            .completed;
                        const output = wire.json_str(inner, "output");
                        const err_txt = wire.json_str(inner, "error");
                        const text_body = if (output.len > 0) output else err_txt;
                        const result_val = wire.json_field(inner, "result");
                        if (tracked == null) {
                            const tool_name = wire.json_str(inner, "tool");
                            const title = if (tool_name.len > 0) tool_name else "tool";
                            try acp_lines.append(
                                arena,
                                try format_tool_call_start(
                                    arena,
                                    session_id,
                                    item_id,
                                    title,
                                    tool_name,
                                    .in_progress,
                                    wire.json_field(inner, "args"),
                                ),
                            );
                        }
                        try acp_lines.append(
                            arena,
                            try format_tool_call_update(
                                arena,
                                session_id,
                                item_id,
                                tool_status,
                                "",
                                text_body,
                                result_val,
                            ),
                        );
                    },
                    .command => {
                        const tool_status: ToolStatus = if (item_status == .failed)
                            .failed
                        else
                            .completed;
                        const output = wire.json_str(inner, "output");
                        try acp_lines.append(
                            arena,
                            try format_tool_call_update(
                                arena,
                                session_id,
                                item_id,
                                tool_status,
                                "",
                                output,
                                null,
                            ),
                        );
                    },
                    else => {},
                }
            },
            .@"stats.updated" => {
                const used = wire.json_u64(data, "context_tokens");
                const size = wire.json_u64(data, "context_window");
                const cost = wire.json_f64(data, "cost");
                try acp_lines.append(
                    arena,
                    try format_usage_update(arena, session_id, used, size, cost),
                );
            },
            .usage => {
                // Direct `usage` event (carries `call` or top-level token counts).
                const call_val = wire.json_field(data, "call") orelse data;
                const used = wire.json_u64(call_val, "input") +
                    wire.json_u64(call_val, "output") +
                    wire.json_u64(call_val, "cache_read") +
                    wire.json_u64(call_val, "cache_write");
                const size = wire.json_u64(data, "context_window");
                const cost = wire.json_f64(call_val, "cost");
                try acp_lines.append(
                    arena,
                    try format_usage_update(arena, session_id, used, size, cost),
                );
            },
            .@"request.opened" => {
                if (is_approval_request_data(data)) {
                    const is_dialog = is_approval_dialog(data);
                    try self.emit_permission_request(arena, session_id, data, is_dialog, acp_lines);
                }
            },
            .@"request.resolved" => {
                const req_id = wire.json_str(data, "request");
                if (req_id.len > 0) {
                    self.remove_permission_by_ymir_id(req_id);
                }
            },
            .@"turn.completed" => {
                const status_str = wire.json_str(data, "status");
                const turn_status = std.meta.stringToEnum(
                    protocol.TurnStatus,
                    status_str,
                ) orelse .completed;
                const stop_reason = map_stop_reason(
                    turn_status,
                    self.active_prompt_cancelled,
                    self.last_failure_text,
                );
                const usage_val = wire.json_field(data, "usage");
                if (self.active_prompt_id_raw.len > 0) {
                    const reply = try format_prompt_result(
                        arena,
                        self.active_prompt_id_raw,
                        stop_reason,
                        usage_val,
                    );
                    try acp_lines.append(arena, reply);
                    self.clear_active_prompt();
                    prompt_done.* = true;
                } else {
                    // Unsolicited mail-triggered turn finished while idle: clear per-turn state.
                    free_slice(self.gpa, &self.last_failure_text);
                    self.clear_items();
                }
            },
        }
    }

    /// Translates a persisted `session/items` array (oldest first) into ACP `session/update` lines.
    pub fn translate_replay_items(
        _: *AcpTranslator,
        arena: Allocator,
        session_id: []const u8,
        items_array_json: []const u8,
    ) Allocator.Error![]const []const u8 {
        var parsed = std.json.parseFromSlice(std.json.Value, arena, items_array_json, .{}) catch
            return &.{};
        defer parsed.deinit();
        if (parsed.value != .array) return &.{};

        var out: std.ArrayList([]const u8) = .empty;
        for (parsed.value.array.items) |item| {
            const item_id = wire.json_str(item, "id");
            const kind_str = wire.json_str(item, "kind");
            const kind = std.meta.stringToEnum(protocol.ItemKind, kind_str) orelse continue;
            const status_str = wire.json_str(item, "status");
            const item_status = std.meta.stringToEnum(
                protocol.ItemStatus,
                status_str,
            ) orelse .completed;
            const inner = wire.json_field(item, "data");

            switch (kind) {
                .user_message => {
                    if (wire.json_bool(inner, "x-ymir/notice")) continue;
                    const txt = wire.json_str(inner, "text");
                    if (txt.len > 0) {
                        try out.append(arena, try format_text_chunk_update(
                            arena,
                            session_id,
                            .user_message_chunk,
                            txt,
                        ));
                    }
                },
                .agent_message => {
                    const txt = wire.json_str(inner, "text");
                    if (txt.len > 0) {
                        try out.append(arena, try format_text_chunk_update(
                            arena,
                            session_id,
                            .agent_message_chunk,
                            txt,
                        ));
                    }
                },
                .reasoning => {
                    const txt = wire.json_str(inner, "text");
                    if (txt.len > 0) {
                        try out.append(arena, try format_text_chunk_update(
                            arena,
                            session_id,
                            .agent_thought_chunk,
                            txt,
                        ));
                    }
                },
                .tool_call => {
                    const tool_name = wire.json_str(inner, "tool");
                    const title = if (tool_name.len > 0) tool_name else "tool";
                    try out.append(
                        arena,
                        try format_tool_call_start(
                            arena,
                            session_id,
                            item_id,
                            title,
                            tool_name,
                            .in_progress,
                            wire.json_field(inner, "args"),
                        ),
                    );
                    if (item_status == .completed or item_status == .failed) {
                        const tool_status: ToolStatus = if (item_status == .failed)
                            .failed
                        else
                            .completed;
                        const output = wire.json_str(inner, "output");
                        const err_txt = wire.json_str(inner, "error");
                        const body = if (output.len > 0) output else err_txt;
                        try out.append(
                            arena,
                            try format_tool_call_update(
                                arena,
                                session_id,
                                item_id,
                                tool_status,
                                "",
                                body,
                                wire.json_field(inner, "result"),
                            ),
                        );
                    }
                },
                .command => {
                    const cmd = wire.json_str(inner, "command");
                    const title = if (cmd.len > 0) cmd else "command";
                    var raw_input: std.ArrayList(u8) = .empty;
                    try raw_input.appendSlice(arena, "{\"command\":");
                    try wire.append_json_string(&raw_input, arena, cmd);
                    try raw_input.append(arena, '}');
                    try out.append(
                        arena,
                        try format_tool_call_start_raw(
                            arena,
                            session_id,
                            item_id,
                            title,
                            "bash",
                            .in_progress,
                            raw_input.items,
                        ),
                    );
                    if (item_status == .completed or item_status == .failed) {
                        const tool_status: ToolStatus = if (item_status == .failed)
                            .failed
                        else
                            .completed;
                        try out.append(
                            arena,
                            try format_tool_call_update(
                                arena,
                                session_id,
                                item_id,
                                tool_status,
                                "",
                                wire.json_str(inner, "output"),
                                null,
                            ),
                        );
                    }
                },
                else => {},
            }
        }
        return out.items;
    }

    /// Updates cached `current_model` and `current_thinking` from a Ymir `settings/read` result.
    pub fn apply_settings_read(
        self: *AcpTranslator,
        arena: Allocator,
        result_json: []const u8,
    ) Allocator.Error!void {
        var parsed = std.json.parseFromSlice(std.json.Value, arena, result_json, .{}) catch return;
        defer parsed.deinit();
        const settings_val = wire.json_field(parsed.value, "settings") orelse return;
        if (settings_val != .array) return;

        for (settings_val.array.items) |entry| {
            const key_str = wire.json_str(entry, "key");
            const key = std.meta.stringToEnum(TrackedSettingKey, key_str) orelse continue;
            const val_field = wire.json_field(entry, "value") orelse continue;
            if (val_field != .string) continue;
            switch (key) {
                .model => try set_owned(self.gpa, &self.current_model, val_field.string),
                .thinking => try set_owned(self.gpa, &self.current_thinking, val_field.string),
            }
        }
    }

    /// Updates cached model list and active model from a Ymir `model/list` result.
    pub fn apply_model_list(
        self: *AcpTranslator,
        arena: Allocator,
        result_json: []const u8,
    ) Allocator.Error!void {
        var parsed = std.json.parseFromSlice(std.json.Value, arena, result_json, .{}) catch return;
        defer parsed.deinit();

        const current = wire.json_str(parsed.value, "current");
        if (current.len > 0) {
            try set_owned(self.gpa, &self.current_model, current);
        }

        const models_val = wire.json_field(parsed.value, "models") orelse return;
        if (models_val != .array) return;
        self.clear_models();
        for (models_val.array.items) |m| {
            if (wire.json_bool(m, "hidden")) continue;
            const provider = wire.json_str(m, "provider");
            const id = wire.json_str(m, "id");
            if (provider.len == 0 or id.len == 0) continue;
            const full_id = try std.fmt.allocPrint(self.gpa, "{s}/{s}", .{ provider, id });
            errdefer self.gpa.free(full_id);
            const raw_name = wire.json_str(m, "name");
            const name = try self.gpa.dupe(u8, if (raw_name.len > 0) raw_name else full_id);
            errdefer self.gpa.free(name);
            try self.models.append(self.gpa, .{ .id = full_id, .name = name });
        }
    }

    /// Records a locally applied config update after `settings/write` succeeds.
    pub fn apply_config_change(
        self: *AcpTranslator,
        config_id: ConfigOptionId,
        value: []const u8,
    ) Allocator.Error!void {
        switch (config_id) {
            .model => try set_owned(self.gpa, &self.current_model, value),
            .thought_level, .thinking_level => try set_owned(
                self.gpa,
                &self.current_thinking,
                value,
            ),
        }
    }

    pub fn format_initialize_result(
        self: *const AcpTranslator,
        arena: Allocator,
        rpc_id_raw: []const u8,
    ) Allocator.Error![]u8 {
        var buf: std.ArrayList(u8) = .empty;
        try buf.appendSlice(arena, "{\"jsonrpc\":\"2.0\",\"id\":");
        try buf.appendSlice(arena, rpc_id_raw);
        try buf.print(
            arena,
            ",\"result\":{{\"protocolVersion\":{d},\"agentInfo\":{{\"name\":\"ymir\",\"version\":",
            .{ACP_PROTOCOL_VERSION},
        );
        try wire.append_json_string(&buf, arena, self.agent_version);
        try buf.appendSlice(
            arena,
            "},\"agentCapabilities\":{\"loadSession\":true,\"promptCapabilities\":" ++
                "{\"image\":false,\"audio\":false,\"embeddedContext\":false}}}}",
        );
        return buf.items;
    }

    pub fn format_session_new_result(
        self: *const AcpTranslator,
        arena: Allocator,
        rpc_id_raw: []const u8,
        session_id: []const u8,
    ) Allocator.Error![]u8 {
        var buf: std.ArrayList(u8) = .empty;
        try buf.appendSlice(arena, "{\"jsonrpc\":\"2.0\",\"id\":");
        try buf.appendSlice(arena, rpc_id_raw);
        try buf.appendSlice(arena, ",\"result\":{\"sessionId\":");
        try wire.append_json_string(&buf, arena, session_id);
        try buf.appendSlice(arena, ",\"configOptions\":");
        try self.append_config_options(&buf, arena);
        try buf.appendSlice(arena, "}}");
        return buf.items;
    }

    pub fn format_config_options_result(
        self: *const AcpTranslator,
        arena: Allocator,
        rpc_id_raw: []const u8,
    ) Allocator.Error![]u8 {
        var buf: std.ArrayList(u8) = .empty;
        try buf.appendSlice(arena, "{\"jsonrpc\":\"2.0\",\"id\":");
        try buf.appendSlice(arena, rpc_id_raw);
        try buf.appendSlice(arena, ",\"result\":{\"configOptions\":");
        try self.append_config_options(&buf, arena);
        try buf.appendSlice(arena, "}}");
        return buf.items;
    }

    fn append_config_options(
        self: *const AcpTranslator,
        buf: *std.ArrayList(u8),
        arena: Allocator,
    ) Allocator.Error!void {
        const cur_thinking = if (self.current_thinking.len > 0)
            self.current_thinking
        else
            "adaptive";
        try buf.append(arena, '[');

        // Model config option.
        try buf.appendSlice(
            arena,
            "{\"id\":\"model\",\"name\":\"Model\",\"category\":\"model\"," ++
                "\"type\":\"select\",\"currentValue\":",
        );
        try wire.append_json_string(buf, arena, self.current_model);
        try buf.appendSlice(arena, ",\"options\":[");
        var wrote_current = false;
        for (self.models.items, 0..) |m, i| {
            if (i > 0) try buf.append(arena, ',');
            if (std.mem.eql(u8, m.id, self.current_model)) wrote_current = true;
            try buf.appendSlice(arena, "{\"value\":");
            try wire.append_json_string(buf, arena, m.id);
            try buf.appendSlice(arena, ",\"name\":");
            try wire.append_json_string(buf, arena, m.name);
            try buf.append(arena, '}');
        }
        if (self.current_model.len > 0 and !wrote_current) {
            if (self.models.items.len > 0) try buf.append(arena, ',');
            try buf.appendSlice(arena, "{\"value\":");
            try wire.append_json_string(buf, arena, self.current_model);
            try buf.appendSlice(arena, ",\"name\":");
            try wire.append_json_string(buf, arena, self.current_model);
            try buf.append(arena, '}');
        }
        try buf.appendSlice(arena, "]},");

        // Thought level config option.
        try buf.appendSlice(
            arena,
            "{\"id\":\"thought_level\",\"name\":\"Thinking Level\"," ++
                "\"category\":\"thought_level\",\"type\":\"select\",\"currentValue\":",
        );
        try wire.append_json_string(buf, arena, cur_thinking);
        try buf.appendSlice(arena, ",\"options\":[");
        for (settings_table.THINKING_VALUES, 0..) |lvl, i| {
            if (i > 0) try buf.append(arena, ',');
            try buf.appendSlice(arena, "{\"value\":");
            try wire.append_json_string(buf, arena, lvl);
            try buf.appendSlice(arena, ",\"name\":");
            try wire.append_json_string(buf, arena, lvl);
            try buf.append(arena, '}');
        }
        try buf.appendSlice(arena, "]}]");
    }

    fn emit_permission_request(
        self: *AcpTranslator,
        arena: Allocator,
        session_id: []const u8,
        req_val: ?std.json.Value,
        is_dialog: bool,
        acp_lines: *std.ArrayList([]const u8),
    ) Allocator.Error!void {
        const ymir_req_id = wire.json_str(req_val, "request");
        if (ymir_req_id.len == 0) return;

        // Runner emits both `request.opened` and `request/approval` for the same request id.
        // Deduplicate so the ACP client receives exactly one `session/request_permission`.
        var existing_it = self.pending_permissions.iterator();
        while (existing_it.next()) |kv| {
            if (std.mem.eql(u8, kv.value_ptr.ymir_request_id, ymir_req_id)) {
                if (is_dialog) kv.value_ptr.is_dialog = true;
                return;
            }
        }

        self.next_acp_rpc_id += 1;
        const acp_id = self.next_acp_rpc_id;
        const owned_sid = try self.gpa.dupe(u8, session_id);
        errdefer self.gpa.free(owned_sid);
        const owned_req = try self.gpa.dupe(u8, ymir_req_id);
        errdefer self.gpa.free(owned_req);
        try self.pending_permissions.put(self.gpa, acp_id, .{
            .acp_rpc_id = acp_id,
            .session_id = owned_sid,
            .ymir_request_id = owned_req,
            .is_dialog = is_dialog,
        });

        const item_id = wire.json_str(req_val, "item");
        const tool_call_id = if (item_id.len > 0) item_id else ymir_req_id;
        const kind_str = wire.json_str(req_val, "kind");
        const tool_name = wire.json_str(req_val, "tool");
        const name = if (tool_name.len > 0)
            tool_name
        else if (kind_str.len > 0)
            kind_str
        else
            "approval";
        const reason = wire.json_str(req_val, "reason");
        const title_field = wire.json_str(req_val, "title");
        const cmd = wire.json_str(req_val, "command");
        const path = wire.json_str(req_val, "path");
        const title = if (title_field.len > 0)
            title_field
        else if (reason.len > 0)
            reason
        else if (cmd.len > 0)
            cmd
        else if (path.len > 0)
            path
        else
            name;

        var buf: std.ArrayList(u8) = .empty;
        try buf.print(
            arena,
            "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"session/request_permission\"," ++
                "\"params\":{{\"sessionId\":",
            .{acp_id},
        );
        try wire.append_json_string(&buf, arena, session_id);
        try buf.appendSlice(arena, ",\"toolCall\":{\"toolCallId\":");
        try wire.append_json_string(&buf, arena, tool_call_id);
        try buf.appendSlice(arena, ",\"title\":");
        try wire.append_json_string(&buf, arena, title);
        try buf.appendSlice(arena, ",\"name\":");
        try wire.append_json_string(&buf, arena, name);
        try buf.appendSlice(arena, ",\"status\":\"pending\",\"rawInput\":{");
        var need_comma = false;
        if (reason.len > 0) {
            try buf.appendSlice(arena, "\"reason\":");
            try wire.append_json_string(&buf, arena, reason);
            need_comma = true;
        }
        if (cmd.len > 0) {
            if (need_comma) try buf.append(arena, ',');
            try buf.appendSlice(arena, "\"command\":");
            try wire.append_json_string(&buf, arena, cmd);
            need_comma = true;
        }
        if (path.len > 0) {
            if (need_comma) try buf.append(arena, ',');
            try buf.appendSlice(arena, "\"path\":");
            try wire.append_json_string(&buf, arena, path);
        }
        try buf.appendSlice(
            arena,
            "}},\"options\":[" ++
                "{\"optionId\":\"allow_once\",\"name\":\"Allow once\"," ++
                "\"kind\":\"allow_once\"}," ++
                "{\"optionId\":\"allow_always\",\"name\":\"Allow always\"," ++
                "\"kind\":\"allow_always\"}," ++
                "{\"optionId\":\"reject_once\",\"name\":\"Reject once\"," ++
                "\"kind\":\"reject_once\"}," ++
                "{\"optionId\":\"reject_always\",\"name\":\"Reject always\"," ++
                "\"kind\":\"reject_always\"}" ++
                "]}}",
        );
        try acp_lines.append(arena, buf.items);
    }

    fn put_item(self: *AcpTranslator, item_id: []const u8, item: TrackedItem) Allocator.Error!void {
        if (item_id.len == 0) return;
        if (self.items.getPtr(item_id)) |existing| {
            existing.* = item;
            return;
        }
        const key = try self.gpa.dupe(u8, item_id);
        errdefer self.gpa.free(key);
        try self.items.put(self.gpa, key, item);
    }

    fn remove_item(self: *AcpTranslator, item_id: []const u8) ?TrackedItem {
        if (self.items.fetchRemove(item_id)) |kv| {
            self.gpa.free(kv.key);
            return kv.value;
        }
        return null;
    }

    fn clear_items(self: *AcpTranslator) void {
        var it = self.items.iterator();
        while (it.next()) |kv| {
            self.gpa.free(kv.key_ptr.*);
        }
        self.items.clearRetainingCapacity();
    }

    fn remove_permission_by_ymir_id(self: *AcpTranslator, ymir_req_id: []const u8) void {
        var found_key: ?u64 = null;
        var it = self.pending_permissions.iterator();
        while (it.next()) |kv| {
            if (std.mem.eql(u8, kv.value_ptr.ymir_request_id, ymir_req_id)) {
                found_key = kv.key_ptr.*;
                break;
            }
        }
        if (found_key) |k| {
            if (self.pending_permissions.fetchRemove(k)) |removed| {
                var val = removed.value;
                val.deinit(self.gpa);
            }
        }
    }

    fn clear_permissions(self: *AcpTranslator) void {
        var it = self.pending_permissions.iterator();
        while (it.next()) |kv| {
            kv.value_ptr.deinit(self.gpa);
        }
        self.pending_permissions.clearRetainingCapacity();
    }

    fn clear_models(self: *AcpTranslator) void {
        for (self.models.items) |m| {
            self.gpa.free(m.id);
            self.gpa.free(m.name);
        }
        self.models.clearRetainingCapacity();
    }
};

// ---------------------------------------------------------------------------
// Pure JSON-RPC formatting and decoding helpers
// ---------------------------------------------------------------------------

pub fn map_stop_reason(
    turn_status: protocol.TurnStatus,
    cancelled: bool,
    failure_text: []const u8,
) StopReason {
    if (cancelled) return .cancelled;
    return switch (turn_status) {
        .completed, .running => .end_turn,
        .interrupted => .cancelled,
        .failed => blk: {
            if (contains_ascii_ci(failure_text, "max_tokens") or
                contains_ascii_ci(failure_text, "max tokens") or
                contains_ascii_ci(failure_text, "context_length") or
                contains_ascii_ci(failure_text, "token limit"))
            {
                break :blk .max_tokens;
            }
            break :blk .refusal;
        },
    };
}

fn contains_ascii_ci(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

fn is_approval_request_data(data: ?std.json.Value) bool {
    const kind_str = wire.json_str(data, "kind");
    const kind = std.meta.stringToEnum(protocol.RequestKind, kind_str) orelse return false;
    return switch (kind) {
        .tool, .command, .file_change, .credential_egress => true,
        .select => is_approval_dialog(data),
        .confirm, .input, .editor => false,
    };
}

fn is_approval_dialog(data: ?std.json.Value) bool {
    const kind_str = wire.json_str(data, "kind");
    const kind = std.meta.stringToEnum(protocol.RequestKind, kind_str) orelse return false;
    if (kind != .select) return false;
    const opts = wire.json_field(data, "options") orelse return false;
    if (opts != .array) return false;
    for (opts.array.items) |opt| {
        const oid = wire.json_str(opt, "id");
        if (std.meta.stringToEnum(protocol.ApprovalDecision, oid) != null) return true;
    }
    return false;
}

pub fn decode_permission_reply(root: std.json.Value, is_dialog: bool) protocol.ApprovalDecision {
    if (wire.json_field(root, "error") != null) return .cancel;
    const res = wire.json_field(root, "result") orelse return .cancel;
    const outcome_obj = wire.json_field(res, "outcome") orelse return .cancel;
    const outcome_str = wire.json_str(outcome_obj, "outcome");
    const outcome_kind = std.meta.stringToEnum(
        PermissionOutcomeKind,
        outcome_str,
    ) orelse return .cancel;
    return switch (outcome_kind) {
        .cancelled => .cancel,
        .selected => blk: {
            const opt_str = wire.json_str(outcome_obj, "optionId");
            const opt_id = std.meta.stringToEnum(
                PermissionOptionId,
                opt_str,
            ) orelse break :blk .deny;
            break :blk switch (opt_id) {
                .allow_once => .once,
                .allow_always => if (is_dialog) .session else .once,
                .reject_once, .reject_always => .deny,
            };
        },
    };
}

pub fn format_error(
    arena: Allocator,
    rpc_id_raw: []const u8,
    code: i64,
    message: []const u8,
) Allocator.Error![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    try buf.appendSlice(arena, "{\"jsonrpc\":\"2.0\",\"id\":");
    try buf.appendSlice(arena, if (rpc_id_raw.len > 0) rpc_id_raw else "null");
    try buf.print(arena, ",\"error\":{{\"code\":{d},\"message\":", .{code});
    try wire.append_json_string(&buf, arena, message);
    try buf.appendSlice(arena, "}}");
    return buf.items;
}

fn format_raw_id(arena: Allocator, id_val: std.json.Value) Allocator.Error![]u8 {
    return switch (id_val) {
        .integer => |n| std.fmt.allocPrint(arena, "{d}", .{n}),
        .string => |s| blk: {
            var buf: std.ArrayList(u8) = .empty;
            try wire.append_json_string(&buf, arena, s);
            break :blk buf.items;
        },
        .null => arena.dupe(u8, "null"),
        else => wire.stringify_json_value(arena, id_val),
    };
}

fn extract_prompt_text(arena: Allocator, blocks: []const std.json.Value) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    for (blocks) |blk| {
        const btype_str = wire.json_str(blk, "type");
        const btype = std.meta.stringToEnum(PromptBlockType, btype_str) orelse continue;
        switch (btype) {
            .text => {
                const txt = wire.json_str(blk, "text");
                if (txt.len == 0) continue;
                if (out.items.len > 0) try out.append(arena, '\n');
                try out.appendSlice(arena, txt);
            },
        }
    }
    return out.items;
}

pub fn format_turn_start(
    arena: Allocator,
    rpc_id: u64,
    session_id: []const u8,
    text: []const u8,
) Allocator.Error![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    try buf.print(
        arena,
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"turn/start\",\"params\":{{\"session\":",
        .{rpc_id},
    );
    try wire.append_json_string(&buf, arena, session_id);
    try buf.appendSlice(arena, ",\"input\":{\"text\":");
    try wire.append_json_string(&buf, arena, text);
    try buf.appendSlice(arena, "}}}");
    return buf.items;
}

pub fn format_turn_interrupt(
    arena: Allocator,
    rpc_id: u64,
    session_id: []const u8,
) Allocator.Error![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    try buf.print(
        arena,
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"turn/interrupt\",\"params\":{{\"session\":",
        .{rpc_id},
    );
    try wire.append_json_string(&buf, arena, session_id);
    try buf.appendSlice(arena, "}}");
    return buf.items;
}

pub fn format_settings_read(
    arena: Allocator,
    rpc_id: u64,
    session_id: []const u8,
) Allocator.Error![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    try buf.print(
        arena,
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"settings/read\",\"params\":{{\"session\":",
        .{rpc_id},
    );
    try wire.append_json_string(&buf, arena, session_id);
    try buf.appendSlice(arena, ",\"keys\":[\"model\",\"thinking\"]}}");
    return buf.items;
}

pub fn format_model_list(
    arena: Allocator,
    rpc_id: u64,
    session_id: []const u8,
) Allocator.Error![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    try buf.print(
        arena,
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"model/list\",\"params\":{{\"session\":",
        .{rpc_id},
    );
    try wire.append_json_string(&buf, arena, session_id);
    try buf.appendSlice(arena, "}}");
    return buf.items;
}

pub fn format_settings_write(
    arena: Allocator,
    rpc_id: u64,
    session_id: []const u8,
    key: []const u8,
    value: []const u8,
) Allocator.Error![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    try buf.print(
        arena,
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"settings/write\",\"params\":{{\"session\":",
        .{rpc_id},
    );
    try wire.append_json_string(&buf, arena, session_id);
    try buf.appendSlice(arena, ",\"scope\":\"session\",\"key\":");
    try wire.append_json_string(&buf, arena, key);
    try buf.appendSlice(arena, ",\"value\":");
    try wire.append_json_string(&buf, arena, value);
    try buf.appendSlice(arena, "}}");
    return buf.items;
}

pub fn format_session_items(
    arena: Allocator,
    rpc_id: u64,
    session_id: []const u8,
    before: []const u8,
    limit: u32,
) Allocator.Error![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    try buf.print(
        arena,
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"session/items\",\"params\":{{\"session\":",
        .{rpc_id},
    );
    try wire.append_json_string(&buf, arena, session_id);
    if (before.len > 0) {
        try buf.appendSlice(arena, ",\"before\":");
        try wire.append_json_string(&buf, arena, before);
    }
    try buf.print(arena, ",\"limit\":{d}}}}}", .{limit});
    return buf.items;
}

pub fn format_request_respond(
    arena: Allocator,
    rpc_id: u64,
    session_id: []const u8,
    request_id: []const u8,
    decision: protocol.ApprovalDecision,
) Allocator.Error![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    try buf.print(
        arena,
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"request/respond\",\"params\":{{\"session\":",
        .{rpc_id},
    );
    try wire.append_json_string(&buf, arena, session_id);
    try buf.appendSlice(arena, ",\"request\":");
    try wire.append_json_string(&buf, arena, request_id);
    try buf.appendSlice(arena, ",\"decision\":");
    try wire.append_json_string(&buf, arena, @tagName(decision));
    try buf.appendSlice(arena, "}}");
    return buf.items;
}

fn format_text_chunk_update(
    arena: Allocator,
    session_id: []const u8,
    kind: SessionUpdateKind,
    text: []const u8,
) Allocator.Error![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    try buf.appendSlice(
        arena,
        "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":",
    );
    try wire.append_json_string(&buf, arena, session_id);
    try buf.appendSlice(arena, ",\"update\":{\"sessionUpdate\":");
    try wire.append_json_string(&buf, arena, @tagName(kind));
    try buf.appendSlice(arena, ",\"content\":{\"type\":\"text\",\"text\":");
    try wire.append_json_string(&buf, arena, text);
    try buf.appendSlice(arena, "}}}}");
    return buf.items;
}

fn format_tool_call_start(
    arena: Allocator,
    session_id: []const u8,
    tool_call_id: []const u8,
    title: []const u8,
    name: []const u8,
    status: ToolStatus,
    args_val: ?std.json.Value,
) Allocator.Error![]u8 {
    const raw_input = if (args_val) |av|
        if (av == .null) "{}" else try wire.stringify_json_value(arena, av)
    else
        "{}";
    return format_tool_call_start_raw(
        arena,
        session_id,
        tool_call_id,
        title,
        name,
        status,
        raw_input,
    );
}

fn format_tool_call_start_raw(
    arena: Allocator,
    session_id: []const u8,
    tool_call_id: []const u8,
    title: []const u8,
    name: []const u8,
    status: ToolStatus,
    raw_input_json: []const u8,
) Allocator.Error![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    try buf.appendSlice(
        arena,
        "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":",
    );
    try wire.append_json_string(&buf, arena, session_id);
    try buf.appendSlice(arena, ",\"update\":{\"sessionUpdate\":\"tool_call\",\"toolCallId\":");
    try wire.append_json_string(&buf, arena, tool_call_id);
    try buf.appendSlice(arena, ",\"title\":");
    try wire.append_json_string(&buf, arena, title);
    if (name.len > 0) {
        try buf.appendSlice(arena, ",\"name\":");
        try wire.append_json_string(&buf, arena, name);
    }
    try buf.appendSlice(arena, ",\"status\":");
    try wire.append_json_string(&buf, arena, @tagName(status));
    try buf.appendSlice(arena, ",\"rawInput\":");
    try buf.appendSlice(arena, if (raw_input_json.len > 0) raw_input_json else "{}");
    try buf.appendSlice(arena, "}}}");
    return buf.items;
}

fn format_tool_call_update(
    arena: Allocator,
    session_id: []const u8,
    tool_call_id: []const u8,
    status: ToolStatus,
    title: []const u8,
    text_body: []const u8,
    raw_output_val: ?std.json.Value,
) Allocator.Error![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    try buf.appendSlice(
        arena,
        "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":",
    );
    try wire.append_json_string(&buf, arena, session_id);
    try buf.appendSlice(
        arena,
        ",\"update\":{\"sessionUpdate\":\"tool_call_update\",\"toolCallId\":",
    );
    try wire.append_json_string(&buf, arena, tool_call_id);
    try buf.appendSlice(arena, ",\"status\":");
    try wire.append_json_string(&buf, arena, @tagName(status));
    if (title.len > 0) {
        try buf.appendSlice(arena, ",\"title\":");
        try wire.append_json_string(&buf, arena, title);
    }
    if (text_body.len > 0) {
        try buf.appendSlice(
            arena,
            ",\"content\":[{\"type\":\"content\",\"content\":{\"type\":\"text\",\"text\":",
        );
        try wire.append_json_string(&buf, arena, text_body);
        try buf.appendSlice(arena, "}}]");
    }
    if (raw_output_val) |ro| {
        if (ro != .null) {
            try buf.appendSlice(arena, ",\"rawOutput\":");
            try buf.appendSlice(arena, try wire.stringify_json_value(arena, ro));
        }
    }
    try buf.appendSlice(arena, "}}}");
    return buf.items;
}

fn format_usage_update(
    arena: Allocator,
    session_id: []const u8,
    used: u64,
    size: u64,
    cost: f64,
) Allocator.Error![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    try buf.appendSlice(
        arena,
        "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":",
    );
    try wire.append_json_string(&buf, arena, session_id);
    try buf.print(
        arena,
        ",\"update\":{{\"sessionUpdate\":\"usage_update\",\"used\":{d},\"size\":{d}",
        .{ used, size },
    );
    if (cost > 0 and std.math.isFinite(cost)) {
        try buf.print(arena, ",\"cost\":{{\"amount\":{d},\"currency\":\"USD\"}}", .{cost});
    }
    try buf.appendSlice(arena, "}}}");
    return buf.items;
}

fn format_prompt_result(
    arena: Allocator,
    rpc_id_raw: []const u8,
    stop_reason: StopReason,
    usage_val: ?std.json.Value,
) Allocator.Error![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    try buf.appendSlice(arena, "{\"jsonrpc\":\"2.0\",\"id\":");
    try buf.appendSlice(arena, rpc_id_raw);
    try buf.appendSlice(arena, ",\"result\":{\"stopReason\":");
    try wire.append_json_string(&buf, arena, @tagName(stop_reason));
    if (usage_val) |u| {
        const inp = wire.json_u64(u, "input");
        const out_tok = wire.json_u64(u, "output");
        const cr = wire.json_u64(u, "cache_read");
        const cw = wire.json_u64(u, "cache_write");
        if (inp > 0 or out_tok > 0 or cr > 0 or cw > 0) {
            try buf.print(
                arena,
                ",\"usage\":{{\"inputTokens\":{d},\"outputTokens\":{d}," ++
                    "\"cachedReadTokens\":{d},\"cachedWriteTokens\":{d}}}",
                .{ inp, out_tok, cr, cw },
            );
        }
    }
    try buf.appendSlice(arena, "}}");
    return buf.items;
}

fn set_owned(gpa: Allocator, slot: *[]u8, value: []const u8) Allocator.Error!void {
    if (value.len == 0) {
        free_slice(gpa, slot);
        return;
    }
    const copy = try gpa.dupe(u8, value);
    free_slice(gpa, slot);
    slot.* = copy;
}

fn free_slice(gpa: Allocator, slot: *[]u8) void {
    if (slot.*.len > 0) {
        gpa.free(slot.*);
        slot.* = &.{};
    }
}

/// Generates a fresh valid Ymir session id (`s_<16 lowercase hex>`).
pub fn generate_session_id(io: std.Io, out_buf: *[2 + SESSION_ID_BYTES * 2]u8) []const u8 {
    var rand_bytes: [SESSION_ID_BYTES]u8 = undefined;
    io.random(&rand_bytes);
    out_buf[0] = 's';
    out_buf[1] = '_';
    const hex = std.fmt.bytesToHex(rand_bytes, .lower);
    @memcpy(out_buf[2..], &hex);
    return out_buf[0..];
}

// ---------------------------------------------------------------------------
// Thin ephemeral stdio + runner child process bridge
// ---------------------------------------------------------------------------

const RunnerSession = struct {
    gpa: Allocator,
    io: std.Io,
    session_id: []u8,
    cwd: []u8,
    child: std.process.Child,
    reader: frame.LineReader,
    reaped: bool = false,

    fn spawn(
        gpa: Allocator,
        io: std.Io,
        self_exe: []const u8,
        base_env: *const std.process.Environ.Map,
        state_dir: []const u8,
        backend: BackendArg,
        cwd: []const u8,
        session_id: []const u8,
    ) !*RunnerSession {
        // Ensure `<cwd>/.ymir/local/project.db` exists before spawning so the runner opens
        // coordination and registers its UDP bell even with OWNER_ENV set and no `--host`.
        ensure_project_db(gpa, io, cwd);

        var child_env = try base_env.clone(gpa);
        defer child_env.deinit();

        // Set owner lifeline to our own process so runner exits even if parent is SIGKILLed.
        if (lifeline.self(io)) |self_ident| {
            var ident_buf: [lifeline.IDENT_BYTES_MAX]u8 = undefined;
            const ident_str = std.fmt.bufPrint(&ident_buf, "{d}:{d}", .{
                self_ident.pid,
                self_ident.start,
            }) catch "";
            if (ident_str.len > 0) {
                try child_env.put(lifeline.OWNER_ENV, ident_str);
            }
        }
        if (state_dir.len > 0) {
            try child_env.put("YMIR_STATE_DIR", state_dir);
        }

        var argv_buf: [12][]const u8 = undefined;
        var argc: usize = 0;
        for ([_][]const u8{
            self_exe,
            "--run",
            "--root",
            cwd,
            "--session",
            session_id,
            "--backend",
            @tagName(backend),
        }) |arg| {
            argv_buf[argc] = arg;
            argc += 1;
        }
        if (state_dir.len > 0) {
            argv_buf[argc] = "--state";
            argv_buf[argc + 1] = state_dir;
            argc += 2;
        }

        const child = try std.process.spawn(io, .{
            .argv = argv_buf[0..argc],
            .cwd = .{ .path = cwd },
            .environ_map = &child_env,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .ignore,
        });
        errdefer {
            var c_copy = child;
            c_copy.kill(io);
        }

        const sess = try gpa.create(RunnerSession);
        errdefer gpa.destroy(sess);
        const owned_sid = try gpa.dupe(u8, session_id);
        errdefer gpa.free(owned_sid);
        const owned_cwd = try gpa.dupe(u8, cwd);
        errdefer gpa.free(owned_cwd);
        const reader = try frame.LineReader.init(gpa, frame.MESSAGE_BYTES_MAX);

        sess.* = .{
            .gpa = gpa,
            .io = io,
            .session_id = owned_sid,
            .cwd = owned_cwd,
            .child = child,
            .reader = reader,
        };
        return sess;
    }

    fn send_line(self: *RunnerSession, line: []const u8) !void {
        const stdin_file = self.child.stdin orelse return error.BrokenPipe;
        try stdin_file.writeStreamingAll(self.io, line);
        try stdin_file.writeStreamingAll(self.io, "\n");
    }

    /// Reads one line from the runner's stdout pipe with an optional timeout (POSIX).
    /// Returns null on EOF or timeout.
    fn read_line(self: *RunnerSession, arena: Allocator, timeout_ms: i32) !?[]const u8 {
        while (true) {
            const next = self.reader.next();
            switch (next.status) {
                .line => return try arena.dupe(u8, next.line),
                .too_long => continue,
                .more => {},
            }
            const stdout_file = self.child.stdout orelse return null;
            if (!IS_WINDOWS and timeout_ms >= 0) {
                if (!poll_readable(stdout_file.handle, timeout_ms)) return null;
            }
            const buf = try self.reader.writable(self.gpa);
            var vectors = [_][]u8{buf};
            const n = stdout_file.readStreaming(self.io, &vectors) catch |err| switch (err) {
                error.EndOfStream => return null,
                else => return err,
            };
            if (n == 0) return null;
            self.reader.commit(n);
        }
    }

    /// Closes stdin for a clean exit, waits briefly, then kills/reaps to leave no orphans.
    fn stop_and_destroy(self: *RunnerSession) void {
        if (!self.reaped) {
            if (self.child.stdin) |f| {
                f.close(self.io);
                self.child.stdin = null;
            }
            // Wait briefly for the runner to see stdin EOF and exit cleanly (flushing SQLite).
            if (!IS_WINDOWS) {
                if (self.child.stdout) |out_f| {
                    var discard: [1024]u8 = undefined;
                    var elapsed_steps: u32 = 0;
                    while (elapsed_steps < 15) : (elapsed_steps += 1) {
                        var pfd = [1]c.pollfd{.{
                            .fd = out_f.handle,
                            .events = c.POLL.IN,
                            .revents = 0,
                        }};
                        const rc = c.poll(&pfd, 1, @divTrunc(CHILD_SHUTDOWN_POLL_MS, 15));
                        if (rc <= 0) break;
                        if ((pfd[0].revents & c.POLL.IN) != 0) {
                            const got = c.read(out_f.handle, &discard, discard.len);
                            if (got <= 0) break;
                        } else if ((pfd[0].revents & (c.POLL.HUP | c.POLL.ERR)) != 0) {
                            break;
                        }
                    }
                    out_f.close(self.io);
                    self.child.stdout = null;
                }
            } else if (self.child.stdout) |out_f| {
                out_f.close(self.io);
                self.child.stdout = null;
            }
            // `kill` is safe even if the child has already exited and guarantees reaping.
            self.child.kill(self.io);
            self.reaped = true;
        }
        self.reader.deinit(self.gpa);
        self.gpa.free(self.session_id);
        self.gpa.free(self.cwd);
        self.gpa.destroy(self);
    }
};

fn ensure_project_db(gpa: Allocator, io: std.Io, cwd: []const u8) void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    _ = project_module.ensure_id(gpa, io, cwd) catch return;
    const state_dir = paths.project_file(arena, .native, cwd, .state) catch return;
    std.Io.Dir.cwd().createDirPath(io, state_dir) catch return;
    const db_path = paths.project_file(arena, .native, cwd, .project_db) catch return;
    const db_path_z = arena.dupeSentinel(u8, db_path, 0) catch return;
    var refusal: store.Refusal = .{};
    var db = store.open(.project, db_path_z, .read_write, &refusal) catch return;
    db.close();
}

fn poll_readable(fd: c.fd_t, timeout_ms: i32) bool {
    while (true) {
        var pfd = [1]c.pollfd{.{
            .fd = fd,
            .events = c.POLL.IN,
            .revents = 0,
        }};
        const rc = c.poll(&pfd, 1, timeout_ms);
        if (rc < 0) {
            if (std.c.errno(rc) == .INTR) continue;
            return false;
        }
        return rc > 0;
    }
}

const AcpServer = struct {
    gpa: Allocator,
    io: std.Io,
    self_exe: []const u8,
    base_env: *const std.process.Environ.Map,
    state_dir: []const u8,
    backend: BackendArg,
    stdin_file: std.Io.File,
    out: *std.Io.Writer,
    stdin_reader: frame.LineReader,
    stdin_eof: bool = false,
    queued_stdin: std.ArrayList([]u8) = .empty,
    translator: AcpTranslator,
    sessions: std.hash_map.String(*RunnerSession) = .empty,

    fn init(
        gpa: Allocator,
        io: std.Io,
        self_exe: []const u8,
        base_env: *const std.process.Environ.Map,
        state_dir: []const u8,
        backend: BackendArg,
        out: *std.Io.Writer,
    ) !AcpServer {
        const stdin_reader = try frame.LineReader.init(gpa, frame.MESSAGE_BYTES_MAX);
        return .{
            .gpa = gpa,
            .io = io,
            .self_exe = self_exe,
            .base_env = base_env,
            .state_dir = state_dir,
            .backend = backend,
            .stdin_file = std.Io.File.stdin(),
            .out = out,
            .stdin_reader = stdin_reader,
            .translator = AcpTranslator.init(gpa, build_options.version),
        };
    }

    fn deinit(self: *AcpServer) void {
        var it = self.sessions.iterator();
        while (it.next()) |kv| {
            self.gpa.free(kv.key_ptr.*);
            kv.value_ptr.*.stop_and_destroy();
        }
        self.sessions.deinit(self.gpa);
        for (self.queued_stdin.items) |line| self.gpa.free(line);
        self.queued_stdin.deinit(self.gpa);
        self.stdin_reader.deinit(self.gpa);
        self.translator.deinit();
    }

    fn write_acp_line(self: *AcpServer, line: []const u8) !void {
        try self.out.writeAll(line);
        try self.out.writeByte('\n');
        try self.out.flush();
    }

    fn next_stdin_line(self: *AcpServer, arena: Allocator) !?[]const u8 {
        if (self.queued_stdin.items.len > 0) {
            const first = self.queued_stdin.orderedRemove(0);
            defer self.gpa.free(first);
            return try arena.dupe(u8, first);
        }
        while (true) {
            const next = self.stdin_reader.next();
            switch (next.status) {
                .line => return try arena.dupe(u8, next.line),
                .too_long => continue,
                .more => {},
            }
            if (self.stdin_eof) return null;
            const buf = try self.stdin_reader.writable(self.gpa);
            var vectors = [_][]u8{buf};
            const n = self.stdin_file.readStreaming(self.io, &vectors) catch |err| switch (err) {
                error.EndOfStream => {
                    self.stdin_eof = true;
                    return null;
                },
                else => return err,
            };
            if (n == 0) {
                self.stdin_eof = true;
                return null;
            }
            self.stdin_reader.commit(n);
        }
    }

    fn serve_loop(self: *AcpServer) !void {
        while (true) {
            var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
            defer arena_state.deinit();
            const arena = arena_state.allocator();

            if (!IS_WINDOWS) {
                try self.drain_idle_runners(arena);
                if (try self.poll_idle_stdin_line(arena)) |line| {
                    try self.dispatch_acp_line(arena, line);
                } else {
                    return;
                }
            } else {
                const line = (try self.next_stdin_line(arena)) orelse return;
                try self.dispatch_acp_line(arena, line);
            }
            if (self.stdin_eof and self.queued_stdin.items.len == 0) return;
        }
    }

    /// Non-blockingly drains buffered and readable stdout lines from all idle sessions so
    /// unsolicited mail-triggered turns forward ACP `session/update` notifications cleanly and
    /// never fill the runner stdout pipe or leave stale `turn.completed` lines behind.
    fn drain_idle_runners(self: *AcpServer, arena: Allocator) !void {
        var it = self.sessions.valueIterator();
        while (it.next()) |sess_ptr| {
            const sess = sess_ptr.*;
            _ = try self.drain_runner_buffer(arena, sess);
            while (sess.child.stdout) |out_f| {
                if (!poll_readable(out_f.handle, 0)) break;
                const buf = try sess.reader.writable(self.gpa);
                const n = c.read(out_f.handle, buf.ptr, buf.len);
                if (n < 0 and std.c.errno(n) == .INTR) continue;
                if (n <= 0) {
                    out_f.close(self.io);
                    sess.child.stdout = null;
                    break;
                }
                sess.reader.commit(@intCast(n));
                _ = try self.drain_runner_buffer(arena, sess);
            }
        }
    }

    /// Waits for either client stdin or any active session's runner stdout while no prompt is
    /// running, forwarding unsolicited runner notifications until a client line arrives or EOF.
    fn poll_idle_stdin_line(self: *AcpServer, arena: Allocator) !?[]const u8 {
        if (self.queued_stdin.items.len > 0) {
            const first = self.queued_stdin.orderedRemove(0);
            defer self.gpa.free(first);
            return try arena.dupe(u8, first);
        }
        while (true) {
            const next = self.stdin_reader.next();
            switch (next.status) {
                .line => return try arena.dupe(u8, next.line),
                .too_long => continue,
                .more => {},
            }
            if (self.stdin_eof) return null;

            var pfds: std.ArrayList(c.pollfd) = .empty;
            var polled_sessions: std.ArrayList(*RunnerSession) = .empty;
            try pfds.append(arena, .{
                .fd = self.stdin_file.handle,
                .events = c.POLL.IN,
                .revents = 0,
            });
            var it = self.sessions.valueIterator();
            while (it.next()) |sess_ptr| {
                const sess = sess_ptr.*;
                if (sess.child.stdout) |out_f| {
                    try pfds.append(arena, .{
                        .fd = out_f.handle,
                        .events = c.POLL.IN,
                        .revents = 0,
                    });
                    try polled_sessions.append(arena, sess);
                }
            }

            const rc = c.poll(pfds.items.ptr, @intCast(pfds.items.len), -1);
            if (rc < 0) {
                if (std.c.errno(rc) == .INTR) continue;
                return null;
            }

            for (polled_sessions.items, 0..) |sess, i| {
                const revents = pfds.items[i + 1].revents;
                if ((revents & (c.POLL.IN | c.POLL.HUP | c.POLL.ERR)) == 0) continue;
                const out_f = sess.child.stdout orelse continue;
                const buf = try sess.reader.writable(self.gpa);
                const n = c.read(out_f.handle, buf.ptr, buf.len);
                if (n < 0 and std.c.errno(n) == .INTR) continue;
                if (n <= 0) {
                    out_f.close(self.io);
                    sess.child.stdout = null;
                    continue;
                }
                sess.reader.commit(@intCast(n));
                _ = try self.drain_runner_buffer(arena, sess);
            }

            if ((pfds.items[0].revents & (c.POLL.IN | c.POLL.HUP | c.POLL.ERR)) != 0) {
                const buf = try self.stdin_reader.writable(self.gpa);
                const n = c.read(self.stdin_file.handle, buf.ptr, buf.len);
                if (n < 0 and std.c.errno(n) == .INTR) continue;
                if (n <= 0) {
                    self.stdin_eof = true;
                    return null;
                }
                self.stdin_reader.commit(@intCast(n));
            }
        }
    }
    fn dispatch_acp_line(self: *AcpServer, arena: Allocator, line: []const u8) !void {
        const action = try self.translator.handle_acp_line(arena, line);
        switch (action) {
            .none => {},
            .reply_client => |reply| try self.write_acp_line(reply),
            .session_new => |req| try self.handle_session_new(arena, req),
            .session_load => |req| try self.handle_session_load(arena, req),
            .session_prompt => |req| try self.handle_session_prompt(arena, req),
            .session_cancel => |req| {
                if (self.sessions.get(req.session_id)) |sess| {
                    sess.send_line(req.runner_line) catch |send_err| {
                        std.log.debug("acp_server: cancel send failed: {t}", .{send_err});
                    };
                }
            },
            .set_config => |req| try self.handle_set_config(arena, req),
            .permission_reply => |req| {
                if (self.sessions.get(req.session_id)) |sess| {
                    sess.send_line(req.runner_line) catch |send_err| {
                        std.log.debug("acp_server: permission send failed: {t}", .{send_err});
                    };
                }
            },
        }
    }

    fn resolve_cwd(self: *AcpServer, arena: Allocator, cwd: []const u8) ?[]u8 {
        var dir = std.Io.Dir.cwd().openDir(self.io, cwd, .{}) catch return null;
        defer dir.close(self.io);
        return dir.realPathFileAlloc(self.io, ".", arena) catch null;
    }

    fn put_session(self: *AcpServer, session_id: []const u8, sess: *RunnerSession) !void {
        if (self.sessions.fetchRemove(session_id)) |old| {
            self.gpa.free(old.key);
            old.value.stop_and_destroy();
        }
        const key = try self.gpa.dupe(u8, session_id);
        errdefer self.gpa.free(key);
        try self.sessions.put(self.gpa, key, sess);
    }

    fn wait_runner_ready(self: *AcpServer, sess: *RunnerSession) !bool {
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        while (true) {
            const line = (try sess.read_line(arena, READY_TIMEOUT_MS)) orelse return false;
            const out = try self.translator.handle_runner_line(arena, sess.session_id, line);
            if (out.runner_ready) return true;
        }
    }

    /// Sends one runner request and waits for its matching JSON-RPC reply, returning result JSON
    /// (or an error message in `err_msg_out`).
    fn runner_call_sync(
        self: *AcpServer,
        arena: Allocator,
        sess: *RunnerSession,
        rpc_id: u64,
        request_line: []const u8,
        err_msg_out: *[]const u8,
    ) !?[]const u8 {
        try sess.send_line(request_line);
        while (true) {
            const line = (try sess.read_line(arena, SYNC_REPLY_TIMEOUT_MS)) orelse return null;
            const res = try self.translator.handle_runner_line(arena, sess.session_id, line);
            for (res.acp_lines) |acp_line| try self.write_acp_line(acp_line);
            if (res.reply_id) |rid| {
                if (rid == rpc_id) {
                    if (res.reply_error_msg.len > 0) {
                        err_msg_out.* = res.reply_error_msg;
                        return null;
                    }
                    return res.reply_result_json;
                }
            }
        }
    }

    fn refresh_config_from_runner(self: *AcpServer, arena: Allocator, sess: *RunnerSession) !void {
        var err_msg: []const u8 = "";
        const sr_id = self.translator.alloc_runner_rpc_id();
        const sr_line = try format_settings_read(arena, sr_id, sess.session_id);
        if (try self.runner_call_sync(arena, sess, sr_id, sr_line, &err_msg)) |sr_res| {
            try self.translator.apply_settings_read(arena, sr_res);
        }

        const ml_id = self.translator.alloc_runner_rpc_id();
        const ml_line = try format_model_list(arena, ml_id, sess.session_id);
        if (try self.runner_call_sync(arena, sess, ml_id, ml_line, &err_msg)) |ml_res| {
            try self.translator.apply_model_list(arena, ml_res);
        }
    }

    fn handle_session_new(self: *AcpServer, arena: Allocator, req: SessionNewReq) !void {
        const real_cwd = self.resolve_cwd(arena, req.cwd) orelse {
            const reply = try format_error(
                arena,
                req.rpc_id_raw,
                JSONRPC_INVALID_PARAMS,
                "Invalid params: cwd does not exist or is not a directory",
            );
            try self.write_acp_line(reply);
            return;
        };

        var sid_buf: [2 + SESSION_ID_BYTES * 2]u8 = undefined;
        const session_id = generate_session_id(self.io, &sid_buf);

        const sess = RunnerSession.spawn(
            self.gpa,
            self.io,
            self.self_exe,
            self.base_env,
            self.state_dir,
            self.backend,
            real_cwd,
            session_id,
        ) catch {
            const reply = try format_error(
                arena,
                req.rpc_id_raw,
                JSONRPC_INTERNAL_ERROR,
                "Failed to spawn runner process",
            );
            try self.write_acp_line(reply);
            return;
        };

        const ready = self.wait_runner_ready(sess) catch false;
        if (!ready) {
            sess.stop_and_destroy();
            const reply = try format_error(
                arena,
                req.rpc_id_raw,
                JSONRPC_INTERNAL_ERROR,
                "Runner exited before ready",
            );
            try self.write_acp_line(reply);
            return;
        }

        errdefer sess.stop_and_destroy();
        try self.put_session(session_id, sess);
        self.refresh_config_from_runner(arena, sess) catch |cfg_err| {
            std.log.debug("acp_server: initial config read failed: {t}", .{cfg_err});
        };

        const reply = try self.translator.format_session_new_result(
            arena,
            req.rpc_id_raw,
            session_id,
        );
        try self.write_acp_line(reply);
    }

    fn handle_session_load(self: *AcpServer, arena: Allocator, req: SessionLoadReq) !void {
        const real_cwd = self.resolve_cwd(arena, req.cwd) orelse {
            const reply = try format_error(
                arena,
                req.rpc_id_raw,
                JSONRPC_INVALID_PARAMS,
                "Invalid params: cwd does not exist or is not a directory",
            );
            try self.write_acp_line(reply);
            return;
        };

        const sess = blk: {
            if (self.sessions.get(req.session_id)) |existing| {
                break :blk existing;
            }
            const spawned = RunnerSession.spawn(
                self.gpa,
                self.io,
                self.self_exe,
                self.base_env,
                self.state_dir,
                self.backend,
                real_cwd,
                req.session_id,
            ) catch {
                const reply = try format_error(
                    arena,
                    req.rpc_id_raw,
                    JSONRPC_INTERNAL_ERROR,
                    "Failed to spawn runner process",
                );
                try self.write_acp_line(reply);
                return;
            };
            const ready = self.wait_runner_ready(spawned) catch false;
            if (!ready) {
                spawned.stop_and_destroy();
                const reply = try format_error(
                    arena,
                    req.rpc_id_raw,
                    JSONRPC_INTERNAL_ERROR,
                    "Runner exited before ready",
                );
                try self.write_acp_line(reply);
                return;
            }
            errdefer spawned.stop_and_destroy();
            try self.put_session(req.session_id, spawned);
            break :blk spawned;
        };

        // Replay persisted session items via `session/items` (paging oldest first).
        try self.replay_session_items(arena, sess);
        self.refresh_config_from_runner(arena, sess) catch |cfg_err| {
            std.log.debug("acp_server: load config read failed: {t}", .{cfg_err});
        };

        const reply = try self.translator.format_config_options_result(arena, req.rpc_id_raw);
        try self.write_acp_line(reply);
    }

    fn replay_session_items(self: *AcpServer, arena: Allocator, sess: *RunnerSession) !void {
        var pages: std.ArrayList([]const u8) = .empty;
        var before: []const u8 = "";
        var page_count: usize = 0;

        while (page_count < REPLAY_PAGES_MAX) : (page_count += 1) {
            var err_msg: []const u8 = "";
            const rpc_id = self.translator.alloc_runner_rpc_id();
            const req_line = try format_session_items(
                arena,
                rpc_id,
                sess.session_id,
                before,
                REPLAY_PAGE_LIMIT,
            );
            const res_json = (try self.runner_call_sync(
                arena,
                sess,
                rpc_id,
                req_line,
                &err_msg,
            )) orelse break;

            var parsed = std.json.parseFromSlice(std.json.Value, arena, res_json, .{}) catch break;
            defer parsed.deinit();
            if (wire.json_field(parsed.value, "items")) |items_val| {
                const items_json = try wire.stringify_json_value(arena, items_val);
                try pages.append(arena, items_json);
            }
            const next_cursor = wire.json_str(parsed.value, "next");
            if (next_cursor.len == 0) break;
            before = try arena.dupe(u8, next_cursor);
        }

        // Pages were fetched newest-page-first; replay oldest-page-first so chunks arrive in order.
        var idx: usize = pages.items.len;
        while (idx > 0) {
            idx -= 1;
            const updates = try self.translator.translate_replay_items(
                arena,
                sess.session_id,
                pages.items[idx],
            );
            for (updates) |u_line| {
                try self.write_acp_line(u_line);
            }
        }
    }

    fn handle_set_config(self: *AcpServer, arena: Allocator, req: SetConfigReq) !void {
        const sess = self.sessions.get(req.session_id) orelse {
            const reply = try format_error(
                arena,
                req.rpc_id_raw,
                JSONRPC_INVALID_PARAMS,
                "Invalid params: unknown sessionId",
            );
            try self.write_acp_line(reply);
            return;
        };

        var err_msg: []const u8 = "";
        const res = self.runner_call_sync(
            arena,
            sess,
            req.runner_rpc_id,
            req.runner_line,
            &err_msg,
        ) catch {
            const reply = try format_error(
                arena,
                req.rpc_id_raw,
                JSONRPC_INTERNAL_ERROR,
                "Failed to write setting on runner",
            );
            try self.write_acp_line(reply);
            return;
        };
        if (res == null) {
            const reply = try format_error(
                arena,
                req.rpc_id_raw,
                JSONRPC_INVALID_PARAMS,
                if (err_msg.len > 0) err_msg else "Setting rejected by runner",
            );
            try self.write_acp_line(reply);
            return;
        }

        try self.translator.apply_config_change(req.config_id, req.value);
        const reply = try self.translator.format_config_options_result(arena, req.rpc_id_raw);
        try self.write_acp_line(reply);
    }

    fn handle_session_prompt(self: *AcpServer, arena: Allocator, req: SessionPromptReq) !void {
        const sess = self.sessions.get(req.session_id) orelse {
            const reply = try format_error(
                arena,
                req.rpc_id_raw,
                JSONRPC_INVALID_PARAMS,
                "Invalid params: unknown sessionId",
            );
            try self.write_acp_line(reply);
            return;
        };
        // Drain any unsolicited mail-turn output already emitted before arming the prompt.
        if (!IS_WINDOWS) try self.drain_idle_runners(arena);
        try self.translator.begin_prompt(req.rpc_id_raw, req.session_id, req.runner_rpc_id);
        sess.send_line(req.runner_line) catch {
            self.translator.clear_active_prompt();
            const reply = try format_error(
                arena,
                req.rpc_id_raw,
                JSONRPC_INTERNAL_ERROR,
                "Failed to send turn/start to runner",
            );
            try self.write_acp_line(reply);
            return;
        };
        // Pump runner stdout and client stdin concurrently until `turn.completed` or EOF.
        try self.pump_active_prompt(sess);
    }

    fn pump_active_prompt(self: *AcpServer, sess: *RunnerSession) !void {
        while (self.translator.is_prompt_active()) {
            var step_arena_state: std.heap.ArenaAllocator = .init(self.gpa);
            defer step_arena_state.deinit();
            const step_arena = step_arena_state.allocator();

            // Drain any complete buffered runner lines first.
            if (try self.drain_runner_buffer(step_arena, sess)) return;
            // Drain any complete buffered stdin lines (e.g. `session/cancel` or permission reply).
            if (try self.drain_stdin_during_prompt(step_arena, sess)) return;

            if (!self.translator.is_prompt_active()) return;

            const stdout_file = sess.child.stdout orelse {
                try self.fail_active_prompt(step_arena, "Runner exited unexpectedly");
                return;
            };

            if (!IS_WINDOWS) {
                var pfds: [2]c.pollfd = undefined;
                var nfds: usize = 0;

                const runner_idx = nfds;
                pfds[nfds] = .{ .fd = stdout_file.handle, .events = c.POLL.IN, .revents = 0 };
                nfds += 1;

                var stdin_idx: ?usize = null;
                if (!self.stdin_eof) {
                    stdin_idx = nfds;
                    pfds[nfds] = .{
                        .fd = self.stdin_file.handle,
                        .events = c.POLL.IN,
                        .revents = 0,
                    };
                    nfds += 1;
                }

                const rc = c.poll(&pfds, @intCast(nfds), -1);
                if (rc < 0) {
                    if (std.c.errno(rc) == .INTR) continue;
                    try self.fail_active_prompt(step_arena, "I/O poll error");
                    return;
                }

                if ((pfds[runner_idx].revents & (c.POLL.IN | c.POLL.HUP | c.POLL.ERR)) != 0) {
                    const buf = try sess.reader.writable(self.gpa);
                    const n = c.read(stdout_file.handle, buf.ptr, buf.len);
                    if (n <= 0) {
                        if (n < 0 and std.c.errno(n) == .INTR) continue;
                        try self.fail_active_prompt(
                            step_arena,
                            "Runner closed stdout before turn completed",
                        );
                        return;
                    }
                    sess.reader.commit(@intCast(n));
                    if (try self.drain_runner_buffer(step_arena, sess)) return;
                }

                if (stdin_idx) |sidx| {
                    if ((pfds[sidx].revents & (c.POLL.IN | c.POLL.HUP | c.POLL.ERR)) != 0) {
                        const buf = try self.stdin_reader.writable(self.gpa);
                        const n = c.read(self.stdin_file.handle, buf.ptr, buf.len);
                        if (n <= 0) {
                            if (n < 0 and std.c.errno(n) == .INTR) continue;
                            self.stdin_eof = true;
                            try self.interrupt_on_eof(step_arena, sess);
                            return;
                        }
                        self.stdin_reader.commit(@intCast(n));
                        if (try self.drain_stdin_during_prompt(step_arena, sess)) return;
                    }
                }
            } else {
                const buf = try sess.reader.writable(self.gpa);
                var vectors = [_][]u8{buf};
                const n = stdout_file.readStreaming(self.io, &vectors) catch |err| switch (err) {
                    error.EndOfStream => {
                        try self.fail_active_prompt(
                            step_arena,
                            "Runner closed stdout before turn completed",
                        );
                        return;
                    },
                    else => return err,
                };
                if (n == 0) {
                    try self.fail_active_prompt(
                        step_arena,
                        "Runner closed stdout before turn completed",
                    );
                    return;
                }
                sess.reader.commit(n);
                if (try self.drain_runner_buffer(step_arena, sess)) return;
            }
        }
    }

    fn drain_runner_buffer(self: *AcpServer, arena: Allocator, sess: *RunnerSession) !bool {
        while (true) {
            const next = sess.reader.next();
            switch (next.status) {
                .more => return false,
                .too_long => continue,
                .line => {
                    const out = try self.translator.handle_runner_line(
                        arena,
                        sess.session_id,
                        next.line,
                    );
                    for (out.acp_lines) |acp_line| {
                        try self.write_acp_line(acp_line);
                    }
                    if (out.prompt_done) return true;
                },
            }
        }
    }

    fn drain_stdin_during_prompt(self: *AcpServer, arena: Allocator, sess: *RunnerSession) !bool {
        while (true) {
            const next = self.stdin_reader.next();
            switch (next.status) {
                .more => return false,
                .too_long => continue,
                .line => {
                    const action = try self.translator.handle_acp_line(arena, next.line);
                    switch (action) {
                        .none => {},
                        .reply_client => |reply| try self.write_acp_line(reply),
                        .session_cancel => |req| {
                            if (self.sessions.get(req.session_id)) |target| {
                                target.send_line(req.runner_line) catch |send_err| {
                                    std.log.debug("acp_server: cancel send: {t}", .{send_err});
                                };
                            } else {
                                sess.send_line(req.runner_line) catch |send_err| {
                                    std.log.debug("acp_server: cancel send: {t}", .{send_err});
                                };
                            }
                        },
                        .permission_reply => |req| {
                            if (self.sessions.get(req.session_id)) |target| {
                                target.send_line(req.runner_line) catch |send_err| {
                                    std.log.debug("acp_server: perm send: {t}", .{send_err});
                                };
                            }
                        },
                        // Queue other pipelined client requests to execute right after this turn.
                        .session_new, .session_load, .session_prompt, .set_config => {
                            const copy = try self.gpa.dupe(u8, next.line);
                            try self.queued_stdin.append(self.gpa, copy);
                        },
                    }
                },
            }
        }
    }

    fn interrupt_on_eof(self: *AcpServer, arena: Allocator, sess: *RunnerSession) !void {
        const rpc_id = self.translator.alloc_runner_rpc_id();
        const line = try format_turn_interrupt(arena, rpc_id, sess.session_id);
        sess.send_line(line) catch |send_err| {
            std.log.debug("acp_server: eof interrupt send: {t}", .{send_err});
        };
        self.translator.clear_active_prompt();
    }

    fn fail_active_prompt(self: *AcpServer, arena: Allocator, msg: []const u8) !void {
        if (!self.translator.is_prompt_active()) return;
        const reply = try format_error(
            arena,
            self.translator.active_prompt_id_raw,
            JSONRPC_INTERNAL_ERROR,
            msg,
        );
        self.translator.clear_active_prompt();
        try self.write_acp_line(reply);
    }
};

/// CLI entry point for `ymir-server acp [--state DIR] [--backend ymir|fake]`.
pub fn run(
    init: std.process.Init,
    args: []const []const u8,
    out: *std.Io.Writer,
    err_out: *std.Io.Writer,
) !u8 {
    const parsed = parse_args(args) orelse {
        try err_out.writeAll(USAGE);
        return 2;
    };
    if (parsed.help) {
        try out.writeAll(USAGE);
        return 0;
    }

    const gpa = init.gpa;
    const io = init.io;
    const arena = init.arena.allocator();

    const self_exe = std.process.executablePathAlloc(io, arena) catch {
        try err_out.writeAll("ymir-server acp: cannot locate executable path\n");
        return 1;
    };

    var server = try AcpServer.init(
        gpa,
        io,
        self_exe,
        init.environ_map,
        parsed.state_dir,
        parsed.backend,
        out,
    );
    defer server.deinit();

    server.serve_loop() catch |err| {
        err_out.print("ymir-server acp: {t}\n", .{err}) catch |w_err| {
            std.log.debug("acp_server: stderr write: {t}", .{w_err});
        };
        return 1;
    };
    return 0;
}
