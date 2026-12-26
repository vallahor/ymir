//! Layer 3 pure wire adapter for Codex CLI (`codex app-server --stdio` JSON-RPC 2.0).
//! No I/O happens here: `encode`, `decode`, and `stderr_line` maintain small per-session state
//! (pending JSON-RPC call ids, active thread and turn ids, cumulative token totals, and denied
//! request counts) and emit normalized `wire.Event`s and reply lines.

const CodexAdapter = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const wire = @import("wire.zig");

pub const DEFAULT_TOOL_NAME = "mcp__ymir__codemode";
pub const DEFAULT_LOGIN_HINT = "codex login";

const METHOD_NOT_FOUND_CODE: i64 = -32601;
const ALLOWED_MCP_SERVER_NAME = "ymir";
const MAX_MCP_STATUS_PAGES: u8 = 32;

/// Closed set of outbound JSON-RPC call kinds tracked by numeric `id`.
const PendingCall = enum {
    initialize,
    thread_start,
    thread_resume,
    mcp_server_status_list,
    turn_start,
    turn_interrupt,
    turn_steer,
};

/// Closed set of incoming server->client JSON-RPC request methods that must be denied.
const ServerRequestMethod = enum {
    @"item/commandExecution/requestApproval",
    @"item/fileChange/requestApproval",
    @"item/permissions/requestApproval",
    applyPatchApproval,
    execCommandApproval,
    @"item/tool/call",
};

/// Closed set of incoming server->client JSON-RPC notification methods handled by this adapter.
const NotificationMethod = enum {
    @"item/agentMessage/delta",
    @"item/reasoning/textDelta",
    @"item/reasoning/summaryTextDelta",
    @"turn/started",
    @"turn/completed",
    @"thread/tokenUsage/updated",
    @"error",
    @"item/started",
    @"item/completed",
    @"item/mcpToolCall/progress",
    @"mcpServer/event/stream/notification",
};

/// Closed set of `turn.status` values in `turn/completed`.
const TurnStatus = enum {
    completed,
    interrupted,
    failed,
    inProgress,
};
/// Closed set of `codexErrorInfo` string variants that represent hard quota exhaustion.
/// Transient rate limits (`rateLimitExceeded`, HTTP 429 retries) are intentionally excluded.
const CodexQuotaError = enum {
    usageLimitExceeded,
    apiKeySpendLimitExceeded,
    projectSpendLimitExceeded,
    organizationSpendLimitExceeded,
    gatewaySpendLimitExceeded,
};

const TokenTotals = struct {
    input: u64 = 0,
    cached_input: u64 = 0,
    cache_write: u64 = 0,
    output: u64 = 0,
    reasoning_output: u64 = 0,
};

gpa: Allocator,
tool_name: []u8,
next_id: i64 = 1,
pending: std.hash_map.Auto(i64, PendingCall) = .empty,
initialized: bool = false,
thread_id: []u8 = &.{},
active_turn_id: []u8 = &.{},
cwd: []u8 = &.{},
model: []u8 = &.{},
level: []u8 = &.{},
resume_thread_id: []u8 = &.{},
pending_ready_model: []u8 = &.{},
mcp_status_pages: u8 = 0,
prev_total: TokenTotals = .{},
resume_baseline_pending: bool = false,
denied_approvals: u32 = 0,
rejected_unknown_requests: u32 = 0,

pub fn init(gpa: Allocator, tool_name: []const u8) Allocator.Error!CodexAdapter {
    const owned_tool = try gpa.dupe(
        u8,
        if (tool_name.len > 0) tool_name else DEFAULT_TOOL_NAME,
    );
    return .{
        .gpa = gpa,
        .tool_name = owned_tool,
    };
}

pub fn deinit(self: *CodexAdapter) void {
    self.gpa.free(self.tool_name);
    self.pending.deinit(self.gpa);
    free_slice(self.gpa, self.thread_id);
    free_slice(self.gpa, self.active_turn_id);
    free_slice(self.gpa, self.cwd);
    free_slice(self.gpa, self.model);
    free_slice(self.gpa, self.level);
    free_slice(self.gpa, self.resume_thread_id);
    free_slice(self.gpa, self.pending_ready_model);
}

/// Encodes one normalized layer 3 command into outbound JSON-RPC lines and/or events.
pub fn encode(
    self: *CodexAdapter,
    arena: Allocator,
    cmd: wire.Command,
) Allocator.Error!wire.Output {
    var lines: std.ArrayList([]const u8) = .empty;
    var events: std.ArrayList(wire.Event) = .empty;

    switch (cmd) {
        .start => |start| {
            try replace_owned(self.gpa, &self.cwd, start.cwd);
            try replace_owned(self.gpa, &self.model, start.model);
            try replace_owned(self.gpa, &self.level, start.level);
            try replace_owned(self.gpa, &self.resume_thread_id, start.@"resume");
            if (!self.initialized) {
                const req_id = try self.alloc_call(.initialize);
                try lines.append(
                    arena,
                    try format_initialize(arena, req_id, start.client_name, start.client_version),
                );
            } else {
                free_slice(self.gpa, self.thread_id);
                self.thread_id = &.{};
                free_slice(self.gpa, self.active_turn_id);
                self.active_turn_id = &.{};
                self.prev_total = .{};
                self.resume_baseline_pending = false;
                try lines.append(arena, try self.format_open_thread(arena));
            }
        },
        .prompt => |p| {
            const req_id = try self.alloc_call(.turn_start);
            try lines.append(arena, try self.format_turn_start(arena, req_id, p.blocks));
            try events.append(arena, .request_start);
        },
        .steer => |p| {
            if (self.thread_id.len > 0 and self.active_turn_id.len > 0) {
                const req_id = try self.alloc_call(.turn_steer);
                try lines.append(arena, try self.format_turn_steer(arena, req_id, p.blocks));
            }
        },
        .cancel => {
            if (self.thread_id.len > 0 and self.active_turn_id.len > 0) {
                const req_id = try self.alloc_call(.turn_interrupt);
                try lines.append(
                    arena,
                    try format_turn_interrupt(arena, req_id, self.thread_id, self.active_turn_id),
                );
            }
        },
        .set_model => |m| {
            try replace_owned(self.gpa, &self.model, m.id);
        },
        .set_level => |l| {
            try replace_owned(self.gpa, &self.level, l.level);
        },
        .permission_answer => {},
        .close => {
            self.initialized = false;
            self.pending.clearRetainingCapacity();
            free_slice(self.gpa, self.thread_id);
            self.thread_id = &.{};
            free_slice(self.gpa, self.active_turn_id);
            self.active_turn_id = &.{};
            free_slice(self.gpa, self.pending_ready_model);
            self.pending_ready_model = &.{};
            self.mcp_status_pages = 0;
            self.prev_total = .{};
            self.resume_baseline_pending = false;
        },
    }

    return .{
        .lines = try lines.toOwnedSlice(arena),
        .events = try events.toOwnedSlice(arena),
    };
}

/// Decodes one newline-delimited JSON-RPC frame from `codex app-server` stdout.
pub fn decode(
    self: *CodexAdapter,
    arena: Allocator,
    line: []const u8,
) Allocator.Error!wire.Output {
    const trimmed = std.mem.trim(u8, line, " \t\r\n");
    if (trimmed.len == 0) return .{};

    var parsed = std.json.parseFromSlice(std.json.Value, arena, trimmed, .{}) catch {
        return .{};
    };
    defer parsed.deinit();

    const root = parsed.value;
    if (root != .object) return .{};

    var lines: std.ArrayList([]const u8) = .empty;
    var events: std.ArrayList(wire.Event) = .empty;

    const method_str = wire.json_str(root, "method");
    const id_val = wire.json_field(root, "id");

    if (method_str.len > 0 and id_val != null) {
        // Server->client request: deny native approvals/tools, reject unknown methods.
        try self.handle_server_request(arena, id_val.?, method_str, &lines);
    } else if (method_str.len > 0) {
        // Server->client notification.
        const params = wire.json_field(root, "params");
        try self.handle_notification(arena, method_str, params, &events);
    } else if (id_val != null) {
        // Response to one of our outbound JSON-RPC requests.
        if (json_to_i64(id_val.?)) |req_id| {
            try self.handle_response(arena, req_id, root, &lines, &events);
        }
    }

    return .{
        .lines = try lines.toOwnedSlice(arena),
        .events = try events.toOwnedSlice(arena),
    };
}

/// Inspects one stderr line from `codex app-server`.
pub fn stderr_line(
    self: *CodexAdapter,
    arena: Allocator,
    text: []const u8,
) Allocator.Error![]const wire.Event {
    _ = self;
    _ = arena;
    _ = text;
    return &.{};
}

fn alloc_call(self: *CodexAdapter, kind: PendingCall) Allocator.Error!i64 {
    const id = self.next_id;
    self.next_id += 1;
    try self.pending.put(self.gpa, id, kind);
    return id;
}

fn format_open_thread(self: *CodexAdapter, arena: Allocator) Allocator.Error![]const u8 {
    if (self.resume_thread_id.len > 0) {
        const req_id = try self.alloc_call(.thread_resume);
        return format_thread_resume(
            arena,
            req_id,
            self.resume_thread_id,
            self.cwd,
            self.model,
        );
    }
    const req_id = try self.alloc_call(.thread_start);
    return format_thread_start(arena, req_id, self.cwd, self.model);
}

fn handle_response(
    self: *CodexAdapter,
    arena: Allocator,
    req_id: i64,
    root: std.json.Value,
    lines: *std.ArrayList([]const u8),
    events: *std.ArrayList(wire.Event),
) Allocator.Error!void {
    const entry = self.pending.fetchRemove(req_id) orelse return;
    const kind = entry.value;

    if (wire.json_field(root, "error")) |err_obj| {
        const msg = wire.json_str(err_obj, "message");
        const text = if (msg.len > 0)
            try arena.dupe(u8, msg)
        else
            "Codex app-server request failed";
        switch (kind) {
            .initialize, .thread_start, .mcp_server_status_list => {
                try events.append(arena, .{ .err = .{ .class = .fatal, .message = text } });
            },
            .thread_resume => {
                // Stored thread could not be resumed: clear id and request a fresh thread restart.
                free_slice(self.gpa, self.resume_thread_id);
                self.resume_thread_id = &.{};
                try events.append(arena, .{ .restart_needed = .{ .why = text } });
            },
            .turn_start => {
                free_slice(self.gpa, self.active_turn_id);
                self.active_turn_id = &.{};
                try events.append(arena, .{
                    .turn_end = .{ .stop = .@"error", .message = text },
                });
            },
            .turn_interrupt, .turn_steer => {},
        }
        return;
    }

    const result = wire.json_field(root, "result") orelse return;
    switch (kind) {
        .initialize => {
            self.initialized = true;
            const init_notif =
                "{\"jsonrpc\":\"2.0\",\"method\":\"initialized\",\"params\":{}}";
            try lines.append(arena, try arena.dupe(u8, init_notif));
            try lines.append(arena, try self.format_open_thread(arena));
        },
        .thread_start, .thread_resume => {
            const thread_obj = wire.json_field(result, "thread");
            const tid = wire.json_str(thread_obj, "id");
            try replace_owned(self.gpa, &self.thread_id, tid);
            free_slice(self.gpa, self.active_turn_id);
            self.active_turn_id = &.{};
            self.prev_total = .{};
            self.resume_baseline_pending = (kind == .thread_resume);
            const reported_model = wire.json_str(result, "model");
            const active_model = if (reported_model.len > 0) reported_model else self.model;
            try replace_owned(self.gpa, &self.pending_ready_model, active_model);
            self.mcp_status_pages = 0;
            const req_id_mcp = try self.alloc_call(.mcp_server_status_list);
            try lines.append(
                arena,
                try format_mcp_server_status_list(arena, req_id_mcp, self.thread_id, ""),
            );
        },
        .mcp_server_status_list => {
            try self.handle_mcp_server_status_list(arena, result, lines, events);
        },
        .turn_start => {
            const turn_obj = wire.json_field(result, "turn");
            const turn_id = wire.json_str(turn_obj, "id");
            if (turn_id.len > 0) {
                try replace_owned(self.gpa, &self.active_turn_id, turn_id);
            }
        },
        .turn_interrupt, .turn_steer => {},
    }
}

fn handle_mcp_server_status_list(
    self: *CodexAdapter,
    arena: Allocator,
    result: std.json.Value,
    lines: *std.ArrayList([]const u8),
    events: *std.ArrayList(wire.Event),
) Allocator.Error!void {
    const data_val = wire.json_field(result, "data") orelse {
        try events.append(arena, .{
            .err = .{
                .class = .fatal,
                .message = "Codex mcpServerStatus/list returned invalid response; refusing session",
            },
        });
        return;
    };
    if (data_val != .array) {
        try events.append(arena, .{
            .err = .{
                .class = .fatal,
                .message = "Codex mcpServerStatus/list returned invalid response; refusing session",
            },
        });
        return;
    }

    var extra: std.ArrayList([]const u8) = .empty;
    for (data_val.array.items) |item| {
        const name = wire.json_str(item, "name");
        if (name.len == 0) {
            try extra.append(arena, "<unnamed>");
        } else if (!std.mem.eql(u8, name, ALLOWED_MCP_SERVER_NAME)) {
            try extra.append(arena, name);
        }
    }
    if (extra.items.len > 0) {
        const joined = try std.mem.join(arena, ", ", extra.items);
        const msg = try std.fmt.allocPrint(
            arena,
            "Codex exposed MCP servers other than ymir ({s}); refusing session",
            .{joined},
        );
        try events.append(arena, .{ .err = .{ .class = .fatal, .message = msg } });
        return;
    }

    const next_cursor = wire.json_str(result, "nextCursor");
    if (next_cursor.len > 0) {
        if (self.mcp_status_pages >= MAX_MCP_STATUS_PAGES) {
            try events.append(arena, .{
                .err = .{
                    .class = .fatal,
                    .message = "Codex mcpServerStatus/list exceeded page limit; refusing session",
                },
            });
            return;
        }
        self.mcp_status_pages += 1;
        const req_id_mcp = try self.alloc_call(.mcp_server_status_list);
        try lines.append(
            arena,
            try format_mcp_server_status_list(arena, req_id_mcp, self.thread_id, next_cursor),
        );
        return;
    }

    const active_model = if (self.pending_ready_model.len > 0)
        self.pending_ready_model
    else
        self.model;
    try events.append(arena, .{
        .ready = .{
            .session_id = try arena.dupe(u8, self.thread_id),
            .model = try arena.dupe(u8, active_model),
        },
    });
}

fn handle_server_request(
    self: *CodexAdapter,
    arena: Allocator,
    id_val: std.json.Value,
    method_str: []const u8,
    lines: *std.ArrayList([]const u8),
) Allocator.Error!void {
    const parsed = std.meta.stringToEnum(ServerRequestMethod, method_str);
    if (parsed) |method| {
        self.denied_approvals += 1;
        const result_json: []const u8 = switch (method) {
            .@"item/commandExecution/requestApproval",
            .@"item/fileChange/requestApproval",
            => "{\"decision\":\"decline\"}",
            .@"item/permissions/requestApproval" => "{\"permissions\":{}}",
            .applyPatchApproval,
            .execCommandApproval,
            => "{\"decision\":\"abort\"}",
            .@"item/tool/call" => "{\"errorMessage\":\"native tool calls are disabled by Ymir\"," ++
                "\"success\":false}",
        };
        try lines.append(arena, try format_jsonrpc_result(arena, id_val, result_json));
    } else {
        self.rejected_unknown_requests += 1;
        const err_line = try format_jsonrpc_error(
            arena,
            id_val,
            METHOD_NOT_FOUND_CODE,
            "unsupported server request",
        );
        try lines.append(arena, err_line);
    }
}

fn handle_notification(
    self: *CodexAdapter,
    arena: Allocator,
    method_str: []const u8,
    params: ?std.json.Value,
    events: *std.ArrayList(wire.Event),
) Allocator.Error!void {
    const method = std.meta.stringToEnum(NotificationMethod, method_str) orelse return;
    const p = params orelse return;

    switch (method) {
        .@"turn/started" => {
            if (!self.matches_thread(wire.json_str(p, "threadId"))) return;
            const turn_obj = wire.json_field(p, "turn");
            const tid = wire.json_str(turn_obj, "id");
            if (tid.len > 0 and self.active_turn_id.len == 0) {
                try replace_owned(self.gpa, &self.active_turn_id, tid);
            }
        },
        .@"item/agentMessage/delta" => {
            if (!self.matches_active_turn(
                wire.json_str(p, "threadId"),
                wire.json_str(p, "turnId"),
            )) return;
            const delta = wire.json_str(p, "delta");
            if (delta.len > 0) {
                try events.append(arena, .{ .text_delta = try arena.dupe(u8, delta) });
            }
        },
        .@"item/reasoning/textDelta", .@"item/reasoning/summaryTextDelta" => {
            if (!self.matches_active_turn(
                wire.json_str(p, "threadId"),
                wire.json_str(p, "turnId"),
            )) return;
            const delta = wire.json_str(p, "delta");
            if (delta.len > 0) {
                try events.append(arena, .{ .thinking_delta = try arena.dupe(u8, delta) });
            }
        },
        .@"thread/tokenUsage/updated" => {
            try self.handle_token_usage(arena, p, events);
        },
        .@"turn/completed" => {
            const turn_obj = wire.json_field(p, "turn") orelse return;
            const turn_id = wire.json_str(turn_obj, "id");
            if (!self.matches_active_turn(wire.json_str(p, "threadId"), turn_id)) return;
            free_slice(self.gpa, self.active_turn_id);
            self.active_turn_id = &.{};

            const status_str = wire.json_str(turn_obj, "status");
            const status = std.meta.stringToEnum(TurnStatus, status_str) orelse .completed;
            const stop: wire.TurnStop = switch (status) {
                .completed, .inProgress => .end_turn,
                .interrupted => .cancelled,
                .failed => .@"error",
            };
            var err_msg: []const u8 = "";
            if (stop == .@"error") {
                if (wire.json_field(turn_obj, "error")) |err_obj| {
                    const msg = wire.json_str(err_obj, "message");
                    if (msg.len > 0) err_msg = try arena.dupe(u8, msg);
                    if (is_quota_exhausted_error(err_obj)) {
                        try events.append(arena, .{
                            .limit = .{
                                .text = if (err_msg.len > 0) err_msg else "usage limit exceeded",
                                .status = .rejected,
                            },
                        });
                    }
                }
            }
            try events.append(arena, .{
                .turn_end = .{ .stop = stop, .message = err_msg },
            });
        },
        .@"error" => {
            if (!self.matches_thread(wire.json_str(p, "threadId"))) return;
            const will_retry = wire.json_bool(p, "willRetry");
            if (will_retry) return;
            const err_obj = wire.json_field(p, "error");
            const msg = wire.json_str(err_obj, "message");
            if (is_quota_exhausted_error(err_obj)) {
                const limit_text = if (msg.len > 0)
                    try arena.dupe(u8, msg)
                else
                    "usage limit exceeded";
                try events.append(arena, .{
                    .limit = .{ .text = limit_text, .status = .rejected },
                });
                return;
            }
            if (msg.len > 0) {
                try events.append(arena, .{
                    .err = .{ .class = .turn, .message = try arena.dupe(u8, msg) },
                });
            }
        },
        // Never turn an MCP or item lifecycle notification into a second tool invocation;
        // layer 2 `McpServer` owns codemode tool execution and events.
        .@"item/started",
        .@"item/completed",
        .@"item/mcpToolCall/progress",
        .@"mcpServer/event/stream/notification",
        => {},
    }
}

fn handle_token_usage(
    self: *CodexAdapter,
    arena: Allocator,
    p: std.json.Value,
    events: *std.ArrayList(wire.Event),
) Allocator.Error!void {
    if (!self.matches_thread(wire.json_str(p, "threadId"))) return;
    const tu = wire.json_field(p, "tokenUsage") orelse return;
    const total_obj = wire.json_field(tu, "total") orelse return;
    const last_obj = wire.json_field(tu, "last");
    const new_total = parse_totals(total_obj);
    const turn_id = wire.json_str(p, "turnId");
    const active = self.active_turn_id.len > 0 and
        (turn_id.len == 0 or std.mem.eql(u8, turn_id, self.active_turn_id));

    if (!active) {
        // Prior-turn or out-of-turn snapshot (for example right after `thread/resume`):
        // record baseline without charging prior turns.
        self.prev_total = new_total;
        self.resume_baseline_pending = false;
        return;
    }

    var delta: TokenTotals = undefined;
    if (self.resume_baseline_pending) {
        // First usage update during a new turn on a resumed thread: use `last` so prior
        // turns carried inside `total` are never charged, then track `total` going forward.
        delta = if (last_obj) |lo| parse_totals(lo) else .{};
        self.prev_total = new_total;
        self.resume_baseline_pending = false;
    } else {
        delta = diff_totals(new_total, self.prev_total);
        self.prev_total = new_total;
    }

    // Keep cached input and reasoning output as breakdowns, not extra tokens.
    const cached = @min(delta.input, delta.cached_input);
    const uncached_input = delta.input -| cached;
    const reasoning = @min(delta.output, delta.reasoning_output);
    const visible_output = delta.output -| reasoning;

    if (uncached_input > 0 or cached > 0 or delta.cache_write > 0 or
        visible_output > 0 or reasoning > 0)
    {
        try events.append(arena, .{
            .usage = .{
                .input = uncached_input,
                .output = visible_output,
                .cache_read = cached,
                .cache_write = delta.cache_write,
                .thought = reasoning,
                .reported = .{
                    .input = true,
                    .output = true,
                    .cache_read = true,
                    .cache_write = delta.cache_write > 0,
                    .thought = true,
                },
            },
        });
    }

    if (wire.json_optional_u64(tu, "modelContextWindow")) |window| {
        if (window > 0) {
            const used = if (last_obj) |lo|
                wire.json_optional_u64(lo, "totalTokens") orelse 0
            else
                0;
            try events.append(arena, .{
                .context = .{ .used = used, .size = window },
            });
        }
    }
}

fn matches_thread(self: *const CodexAdapter, tid: []const u8) bool {
    if (self.thread_id.len == 0 or tid.len == 0) return true;
    return std.mem.eql(u8, self.thread_id, tid);
}

fn matches_active_turn(self: *const CodexAdapter, tid: []const u8, turn_id: []const u8) bool {
    if (!self.matches_thread(tid)) return false;
    if (self.active_turn_id.len == 0) return true;
    if (turn_id.len == 0) return true;
    return std.mem.eql(u8, self.active_turn_id, turn_id);
}

fn parse_totals(obj: std.json.Value) TokenTotals {
    return .{
        .input = wire.json_optional_u64(obj, "inputTokens") orelse 0,
        .cached_input = wire.json_optional_u64(obj, "cachedInputTokens") orelse 0,
        .cache_write = wire.json_optional_u64(obj, "cacheWriteInputTokens") orelse 0,
        .output = wire.json_optional_u64(obj, "outputTokens") orelse 0,
        .reasoning_output = wire.json_optional_u64(obj, "reasoningOutputTokens") orelse 0,
    };
}

fn diff_totals(curr: TokenTotals, prev: TokenTotals) TokenTotals {
    return .{
        .input = curr.input -| prev.input,
        .cached_input = curr.cached_input -| prev.cached_input,
        .cache_write = curr.cache_write -| prev.cache_write,
        .output = curr.output -| prev.output,
        .reasoning_output = curr.reasoning_output -| prev.reasoning_output,
    };
}

/// Shared JSON config fragment applied to both `thread/start` and `thread/resume` so native
/// collaboration, shell, apps, hooks, browser, computer use, and web search stay disabled.
pub const THREAD_RESTRICTIONS_CONFIG_JSON =
    "{\"agents\":{\"enabled\":false}," ++
    "\"approvals_reviewer\":\"user\"," ++
    "\"features\":{" ++
    "\"multi_agent\":false," ++
    "\"multi_agent_v2\":false," ++
    "\"plugins\":false," ++
    "\"view_image\":false," ++
    "\"apps\":false," ++
    "\"hooks\":false," ++
    "\"shell_tool\":false," ++
    "\"sleep_tool\":false," ++
    "\"browser_use\":false," ++
    "\"computer_use\":false," ++
    "\"image_generation\":false," ++
    "\"goals\":false," ++
    "\"tool_suggest\":false" ++
    "}," ++
    "\"web_search\":\"disabled\",\"plugins\":{}}";

fn format_initialize(
    arena: Allocator,
    req_id: i64,
    client_name: []const u8,
    client_version: []const u8,
) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(
        arena,
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"initialize\"," ++
            "\"params\":{{\"clientInfo\":{{\"name\":",
        .{req_id},
    );
    const name = if (client_name.len > 0) client_name else "ymir";
    const ver = if (client_version.len > 0) client_version else "0.1.0";
    try wire.append_json_string(&out, arena, name);
    try out.appendSlice(arena, ",\"version\":");
    try wire.append_json_string(&out, arena, ver);
    try out.appendSlice(arena, "},\"capabilities\":{\"experimentalApi\":false}}}");
    return out.toOwnedSlice(arena);
}

fn format_thread_start(
    arena: Allocator,
    req_id: i64,
    cwd: []const u8,
    model: []const u8,
) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(
        arena,
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"thread/start\"," ++
            "\"params\":{{\"sandbox\":\"read-only\",\"approvalPolicy\":\"on-request\"," ++
            "\"approvalsReviewer\":\"user\",\"config\":{s}",
        .{ req_id, THREAD_RESTRICTIONS_CONFIG_JSON },
    );
    if (cwd.len > 0) {
        try out.appendSlice(arena, ",\"cwd\":");
        try wire.append_json_string(&out, arena, cwd);
    }
    if (model.len > 0) {
        try out.appendSlice(arena, ",\"model\":");
        try wire.append_json_string(&out, arena, model);
    }
    try out.appendSlice(arena, "}}");
    return out.toOwnedSlice(arena);
}

fn format_thread_resume(
    arena: Allocator,
    req_id: i64,
    thread_id: []const u8,
    cwd: []const u8,
    model: []const u8,
) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(
        arena,
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"thread/resume\",\"params\":{{\"threadId\":",
        .{req_id},
    );
    try wire.append_json_string(&out, arena, thread_id);
    try out.appendSlice(
        arena,
        ",\"sandbox\":\"read-only\",\"approvalPolicy\":\"on-request\"," ++
            "\"approvalsReviewer\":\"user\",\"config\":" ++
            THREAD_RESTRICTIONS_CONFIG_JSON,
    );
    if (cwd.len > 0) {
        try out.appendSlice(arena, ",\"cwd\":");
        try wire.append_json_string(&out, arena, cwd);
    }
    if (model.len > 0) {
        try out.appendSlice(arena, ",\"model\":");
        try wire.append_json_string(&out, arena, model);
    }
    try out.appendSlice(arena, "}}");
    return out.toOwnedSlice(arena);
}

fn is_quota_exhausted_error(err_obj: ?std.json.Value) bool {
    const info = wire.json_field(err_obj, "codexErrorInfo") orelse return false;
    return switch (info) {
        .string => |s| std.meta.stringToEnum(CodexQuotaError, s) != null,
        else => false,
    };
}

fn append_user_input_blocks(
    out: *std.ArrayList(u8),
    arena: Allocator,
    blocks: []const wire.Block,
) Allocator.Error!void {
    for (blocks, 0..) |blk, i| {
        if (i > 0) try out.append(arena, ',');
        switch (blk) {
            .text => |t| {
                try out.appendSlice(arena, "{\"type\":\"text\",\"text\":");
                try wire.append_json_string(out, arena, t);
                try out.append(arena, '}');
            },
            .image => |img| {
                try out.appendSlice(arena, "{\"type\":\"image\",\"url\":");
                const uri = try std.fmt.allocPrint(
                    arena,
                    "data:{s};base64,{s}",
                    .{ img.media_type, img.data },
                );
                try wire.append_json_string(out, arena, uri);
                try out.append(arena, '}');
            },
        }
    }
}

fn format_turn_start(
    self: *const CodexAdapter,
    arena: Allocator,
    req_id: i64,
    blocks: []const wire.Block,
) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(
        arena,
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"turn/start\",\"params\":{{\"threadId\":",
        .{req_id},
    );
    try wire.append_json_string(&out, arena, self.thread_id);
    try out.appendSlice(arena, ",\"input\":[");
    try append_user_input_blocks(&out, arena, blocks);
    try out.appendSlice(
        arena,
        "],\"approvalPolicy\":\"on-request\",\"approvalsReviewer\":\"user\"," ++
            "\"sandboxPolicy\":{\"type\":\"readOnly\"}",
    );
    if (self.model.len > 0) {
        try out.appendSlice(arena, ",\"model\":");
        try wire.append_json_string(&out, arena, self.model);
    }
    if (self.level.len > 0) {
        try out.appendSlice(arena, ",\"effort\":");
        try wire.append_json_string(&out, arena, self.level);
    }
    try out.appendSlice(arena, "}}");
    return out.toOwnedSlice(arena);
}

fn format_turn_steer(
    self: *const CodexAdapter,
    arena: Allocator,
    req_id: i64,
    blocks: []const wire.Block,
) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(
        arena,
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"turn/steer\",\"params\":{{\"threadId\":",
        .{req_id},
    );
    try wire.append_json_string(&out, arena, self.thread_id);
    try out.appendSlice(arena, ",\"expectedTurnId\":");
    try wire.append_json_string(&out, arena, self.active_turn_id);
    try out.appendSlice(arena, ",\"input\":[");
    try append_user_input_blocks(&out, arena, blocks);
    try out.appendSlice(arena, "]}}");
    return out.toOwnedSlice(arena);
}

fn format_mcp_server_status_list(
    arena: Allocator,
    req_id: i64,
    thread_id: []const u8,
    cursor: []const u8,
) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(
        arena,
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"mcpServerStatus/list\"," ++
            "\"params\":{{\"detail\":\"toolsAndAuthOnly\"",
        .{req_id},
    );
    if (thread_id.len > 0) {
        try out.appendSlice(arena, ",\"threadId\":");
        try wire.append_json_string(&out, arena, thread_id);
    }
    if (cursor.len > 0) {
        try out.appendSlice(arena, ",\"cursor\":");
        try wire.append_json_string(&out, arena, cursor);
    }
    try out.appendSlice(arena, "}}");
    return out.toOwnedSlice(arena);
}

fn format_turn_interrupt(
    arena: Allocator,
    req_id: i64,
    thread_id: []const u8,
    turn_id: []const u8,
) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(
        arena,
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"turn/interrupt\",\"params\":{{\"threadId\":",
        .{req_id},
    );
    try wire.append_json_string(&out, arena, thread_id);
    try out.appendSlice(arena, ",\"turnId\":");
    try wire.append_json_string(&out, arena, turn_id);
    try out.appendSlice(arena, "}}");
    return out.toOwnedSlice(arena);
}

fn format_jsonrpc_result(
    arena: Allocator,
    id_val: std.json.Value,
    result_json: []const u8,
) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, "{\"jsonrpc\":\"2.0\",\"id\":");
    try append_json_id(&out, arena, id_val);
    try out.appendSlice(arena, ",\"result\":");
    try out.appendSlice(arena, result_json);
    try out.append(arena, '}');
    return out.toOwnedSlice(arena);
}

fn format_jsonrpc_error(
    arena: Allocator,
    id_val: std.json.Value,
    code: i64,
    message: []const u8,
) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, "{\"jsonrpc\":\"2.0\",\"id\":");
    try append_json_id(&out, arena, id_val);
    try out.print(arena, ",\"error\":{{\"code\":{d},\"message\":", .{code});
    try wire.append_json_string(&out, arena, message);
    try out.appendSlice(arena, "}}");
    return out.toOwnedSlice(arena);
}

fn append_json_id(
    out: *std.ArrayList(u8),
    arena: Allocator,
    id_val: std.json.Value,
) Allocator.Error!void {
    switch (id_val) {
        .integer => |n| try out.print(arena, "{d}", .{n}),
        .string => |s| try wire.append_json_string(out, arena, s),
        else => try out.appendSlice(arena, "null"),
    }
}

fn json_to_i64(val: std.json.Value) ?i64 {
    return switch (val) {
        .integer => |n| n,
        else => null,
    };
}

fn replace_owned(gpa: Allocator, slot: *[]u8, value: []const u8) Allocator.Error!void {
    const duped: []u8 = if (value.len > 0) try gpa.dupe(u8, value) else &.{};
    free_slice(gpa, slot.*);
    slot.* = duped;
}

fn free_slice(gpa: Allocator, slice: []u8) void {
    if (slice.len > 0) gpa.free(slice);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "wire_codex: handshake sets agents.enabled=false before first turn and streams deltas" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var adapter = try CodexAdapter.init(testing.allocator, DEFAULT_TOOL_NAME);
    defer adapter.deinit();

    const start_out = try adapter.encode(arena, .{
        .start = .{
            .cwd = "/workspace",
            .model = "gpt-6-luna",
            .level = "high",
            .client_name = "ymir",
            .client_version = "0.1.0",
        },
    });
    try testing.expectEqual(@as(usize, 1), start_out.lines.len);
    try testing.expect(std.mem.find(u8, start_out.lines[0], "\"method\":\"initialize\"") != null);

    // Response to initialize -> sends initialized + thread/start with agents.enabled=false.
    const init_out = try adapter.decode(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"userAgent\":\"codex/0.174.0\"}}",
    );
    try testing.expectEqual(@as(usize, 2), init_out.lines.len);
    try testing.expect(std.mem.find(u8, init_out.lines[0], "\"method\":\"initialized\"") != null);
    try testing.expect(std.mem.find(u8, init_out.lines[1], "\"method\":\"thread/start\"") != null);
    try testing.expect(
        std.mem.find(u8, init_out.lines[1], "\"agents\":{\"enabled\":false}") != null,
    );
    try testing.expect(
        std.mem.find(u8, init_out.lines[1], "\"sandbox\":\"read-only\"") != null,
    );
    try testing.expect(
        std.mem.find(u8, init_out.lines[1], "\"approvalPolicy\":\"on-request\"") != null,
    );

    // Response to thread/start -> mcpServerStatus/list check before ready.
    const thread_out = try adapter.decode(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":" ++
            "{\"thread\":{\"id\":\"thr-1\"},\"model\":\"gpt-6-luna\"}}",
    );
    try testing.expectEqual(@as(usize, 0), thread_out.events.len);
    try testing.expectEqual(@as(usize, 1), thread_out.lines.len);
    try testing.expect(
        std.mem.find(u8, thread_out.lines[0], "\"method\":\"mcpServerStatus/list\"") != null,
    );

    const status_out = try adapter.decode(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"data\":[" ++
            "{\"name\":\"ymir\",\"authStatus\":\"unsupported\",\"tools\":{}," ++
            "\"resources\":[],\"resourceTemplates\":[]}]}}",
    );
    try testing.expectEqual(@as(usize, 1), status_out.events.len);
    try testing.expectEqualStrings("thr-1", status_out.events[0].ready.session_id);
    try testing.expectEqualStrings("gpt-6-luna", status_out.events[0].ready.model);

    // Prompt -> turn/start.
    const prompt_out = try adapter.encode(arena, .{
        .prompt = .{ .blocks = &.{.{ .text = "hello" }} },
    });
    try testing.expectEqual(@as(usize, 1), prompt_out.lines.len);
    try testing.expect(std.mem.find(u8, prompt_out.lines[0], "\"method\":\"turn/start\"") != null);
    try testing.expect(std.mem.find(u8, prompt_out.lines[0], "\"threadId\":\"thr-1\"") != null);
    try testing.expect(std.mem.find(u8, prompt_out.lines[0], "\"effort\":\"high\"") != null);

    // turn/start response binds turn id.
    _ = try adapter.decode(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":4,\"result\":" ++
            "{\"turn\":{\"id\":\"turn-1\",\"status\":\"inProgress\",\"items\":[]}}}",
    );

    // Unrelated thread/turn delta is ignored.
    const foreign = try adapter.decode(
        arena,
        "{\"method\":\"item/agentMessage/delta\",\"params\":" ++
            "{\"threadId\":\"other\",\"turnId\":\"turn-1\",\"itemId\":\"i1\",\"delta\":\"wrong\"}}",
    );
    try testing.expectEqual(@as(usize, 0), foreign.events.len);

    // Matching reasoning + text deltas stream.
    const think = try adapter.decode(
        arena,
        "{\"method\":\"item/reasoning/textDelta\",\"params\":" ++
            "{\"threadId\":\"thr-1\",\"turnId\":\"turn-1\",\"itemId\":\"r1\"," ++
            "\"contentIndex\":0,\"delta\":\"plan\"}}",
    );
    try testing.expectEqual(@as(usize, 1), think.events.len);
    try testing.expectEqualStrings("plan", think.events[0].thinking_delta);

    const delta = try adapter.decode(
        arena,
        "{\"method\":\"item/agentMessage/delta\",\"params\":" ++
            "{\"threadId\":\"thr-1\",\"turnId\":\"turn-1\",\"itemId\":\"m1\",\"delta\":\"hi!\"}}",
    );
    try testing.expectEqual(@as(usize, 1), delta.events.len);
    try testing.expectEqualStrings("hi!", delta.events[0].text_delta);

    // MCP notifications never create a second tool invocation.
    const mcp_note = try adapter.decode(
        arena,
        "{\"method\":\"item/mcpToolCall/progress\",\"params\":" ++
            "{\"threadId\":\"thr-1\",\"turnId\":\"turn-1\",\"itemId\":\"t1\",\"message\":\"run\"}}",
    );
    try testing.expectEqual(@as(usize, 0), mcp_note.events.len);

    // Cancel sends turn/interrupt with active thread and turn ids.
    const cancel_out = try adapter.encode(arena, .cancel);
    try testing.expectEqual(@as(usize, 1), cancel_out.lines.len);
    try testing.expect(
        std.mem.find(u8, cancel_out.lines[0], "\"method\":\"turn/interrupt\"") != null,
    );
    try testing.expect(std.mem.find(u8, cancel_out.lines[0], "\"turnId\":\"turn-1\"") != null);

    // turn/completed -> turn_end.
    const done_out = try adapter.decode(
        arena,
        "{\"method\":\"turn/completed\",\"params\":" ++
            "{\"threadId\":\"thr-1\",\"turn\":" ++
            "{\"id\":\"turn-1\",\"status\":\"completed\",\"items\":[]}}}",
    );
    try testing.expectEqual(@as(usize, 1), done_out.events.len);
    try testing.expectEqual(wire.TurnStop.end_turn, done_out.events[0].turn_end.stop);
}

test "wire_codex: denies every native approval and rejects unknown server requests" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var adapter = try CodexAdapter.init(testing.allocator, DEFAULT_TOOL_NAME);
    defer adapter.deinit();

    const cmd_req = try adapter.decode(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":10,\"method\":" ++
            "\"item/commandExecution/requestApproval\",\"params\":{\"command\":\"pwd\"}}",
    );
    try testing.expectEqual(@as(usize, 1), cmd_req.lines.len);
    try testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"id\":10,\"result\":{\"decision\":\"decline\"}}",
        cmd_req.lines[0],
    );

    const patch_req = try adapter.decode(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":11,\"method\":" ++
            "\"item/fileChange/requestApproval\",\"params\":{}}",
    );
    try testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"id\":11,\"result\":{\"decision\":\"decline\"}}",
        patch_req.lines[0],
    );

    const perm_req = try adapter.decode(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":12,\"method\":" ++
            "\"item/permissions/requestApproval\",\"params\":{}}",
    );
    try testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"id\":12,\"result\":{\"permissions\":{}}}",
        perm_req.lines[0],
    );

    const dyn_req = try adapter.decode(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":13,\"method\":\"item/tool/call\",\"params\":{\"name\":\"x\"}}",
    );
    try testing.expect(std.mem.find(u8, dyn_req.lines[0], "\"success\":false") != null);

    const unknown_req = try adapter.decode(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":14,\"method\":\"future/unknownMethod\",\"params\":{}}",
    );
    try testing.expectEqual(@as(usize, 1), unknown_req.lines.len);
    try testing.expect(std.mem.find(u8, unknown_req.lines[0], "-32601") != null);

    try testing.expectEqual(@as(u32, 4), adapter.denied_approvals);
    try testing.expectEqual(@as(u32, 1), adapter.rejected_unknown_requests);
}

test "wire_codex: token usage avoids double-counting and skips prior turns on resume" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var adapter = try CodexAdapter.init(testing.allocator, DEFAULT_TOOL_NAME);
    defer adapter.deinit();

    // Resume stored thread thr-prev.
    _ = try adapter.encode(arena, .{
        .start = .{ .cwd = "/workspace", .@"resume" = "thr-prev" },
    });
    const init_out = try adapter.decode(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"userAgent\":\"codex/0.174.0\"}}",
    );
    try testing.expect(std.mem.find(u8, init_out.lines[1], "\"method\":\"thread/resume\"") != null);
    try testing.expect(std.mem.find(u8, init_out.lines[1], "\"threadId\":\"thr-prev\"") != null);
    try testing.expect(
        std.mem.find(u8, init_out.lines[1], "\"agents\":{\"enabled\":false}") != null,
    );

    _ = try adapter.decode(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":" ++
            "{\"thread\":{\"id\":\"thr-prev\"},\"model\":\"gpt-6-luna\"}}",
    );
    _ = try adapter.decode(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"data\":[" ++
            "{\"name\":\"ymir\",\"authStatus\":\"unsupported\",\"tools\":{}," ++
            "\"resources\":[],\"resourceTemplates\":[]}]}}",
    );

    // Start new turn on resumed thread.
    _ = try adapter.encode(arena, .{ .prompt = .{ .blocks = &.{.{ .text = "next" }} } });
    _ = try adapter.decode(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":4,\"result\":" ++
            "{\"turn\":{\"id\":\"turn-2\",\"status\":\"inProgress\",\"items\":[]}}}",
    );

    // First usage update carries prior turns in `total` and only this turn in `last`.
    const usage_frame =
        "{\"method\":\"thread/tokenUsage/updated\",\"params\":" ++
        "{\"threadId\":\"thr-prev\",\"turnId\":\"turn-2\",\"tokenUsage\":{" ++
        "\"total\":{\"inputTokens\":1200,\"cachedInputTokens\":550," ++
        "\"cacheWriteInputTokens\":0,\"outputTokens\":480," ++
        "\"reasoningOutputTokens\":120,\"totalTokens\":1680}," ++
        "\"last\":{\"inputTokens\":200,\"cachedInputTokens\":50," ++
        "\"cacheWriteInputTokens\":0,\"outputTokens\":80," ++
        "\"reasoningOutputTokens\":20,\"totalTokens\":280}," ++
        "\"modelContextWindow\":272000}}}";
    const usage_first = try adapter.decode(arena, usage_frame);
    try testing.expectEqual(@as(usize, 2), usage_first.events.len);
    // Input is 200-50=150 uncached + 50 cache_read; output is 80-20=60 visible + 20 thought.
    try testing.expectEqual(@as(u64, 150), usage_first.events[0].usage.input);
    try testing.expectEqual(@as(u64, 50), usage_first.events[0].usage.cache_read);
    try testing.expectEqual(@as(u64, 60), usage_first.events[0].usage.output);
    try testing.expectEqual(@as(u64, 20), usage_first.events[0].usage.thought);
    try testing.expectEqual(@as(u64, 280), usage_first.events[1].context.used);
    try testing.expectEqual(@as(u64, 272_000), usage_first.events[1].context.size);

    // Identical repeated thread total emits no duplicate usage event.
    const u_dup = try adapter.decode(arena, usage_frame);
    try testing.expectEqual(@as(usize, 1), u_dup.events.len);
    try testing.expect(u_dup.events[0] == .context);
}

test "wire_codex: fails closed when mcpServerStatus/list reports extra MCP server" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var adapter = try CodexAdapter.init(testing.allocator, DEFAULT_TOOL_NAME);
    defer adapter.deinit();

    _ = try adapter.encode(arena, .{
        .start = .{ .cwd = "/workspace", .model = "gpt-6-luna" },
    });
    _ = try adapter.decode(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"userAgent\":\"codex/0.174.0\"}}",
    );

    // thread/start must trigger mcpServerStatus/list and must NOT emit ready yet.
    const thread_out = try adapter.decode(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":" ++
            "{\"thread\":{\"id\":\"thr-1\"},\"model\":\"gpt-6-luna\"}}",
    );
    try testing.expectEqual(@as(usize, 0), thread_out.events.len);
    try testing.expectEqual(@as(usize, 1), thread_out.lines.len);
    try testing.expect(
        std.mem.find(u8, thread_out.lines[0], "\"method\":\"mcpServerStatus/list\"") != null,
    );

    // Extra server "other" alongside "ymir" must emit a fatal error (no ready).
    const status_out = try adapter.decode(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"data\":[" ++
            "{\"name\":\"ymir\",\"authStatus\":\"unsupported\",\"tools\":{}," ++
            "\"resources\":[],\"resourceTemplates\":[]}," ++
            "{\"name\":\"other\",\"authStatus\":\"unsupported\",\"tools\":{}," ++
            "\"resources\":[],\"resourceTemplates\":[]}" ++
            "]}}",
    );
    try testing.expectEqual(@as(usize, 1), status_out.events.len);
    try testing.expectEqual(wire.ErrorClass.fatal, status_out.events[0].err.class);
    try testing.expect(std.mem.find(u8, status_out.events[0].err.message, "other") != null);
}

test "wire_codex: enforces view_image=false, plugins=false, and approvalsReviewer=user" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var adapter = try CodexAdapter.init(testing.allocator, DEFAULT_TOOL_NAME);
    defer adapter.deinit();

    _ = try adapter.encode(arena, .{
        .start = .{ .cwd = "/workspace", .model = "gpt-6-luna" },
    });
    const init_out = try adapter.decode(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"userAgent\":\"codex/0.174.0\"}}",
    );
    const ts_line = init_out.lines[1];
    try testing.expect(std.mem.find(u8, ts_line, "\"view_image\":false") != null);
    try testing.expect(std.mem.find(u8, ts_line, "\"plugins\":false") != null);
    try testing.expect(std.mem.find(u8, ts_line, "\"approvalsReviewer\":\"user\"") != null);

    // Complete thread/start and mcpServerStatus/list (ymir only) -> ready.
    _ = try adapter.decode(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":" ++
            "{\"thread\":{\"id\":\"thr-1\"},\"model\":\"gpt-6-luna\"}}",
    );
    _ = try adapter.decode(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"data\":[" ++
            "{\"name\":\"ymir\",\"authStatus\":\"unsupported\",\"tools\":{}," ++
            "\"resources\":[],\"resourceTemplates\":[]}]}}",
    );

    // turn/start must also send approvalsReviewer=user.
    const turn_out = try adapter.encode(arena, .{
        .prompt = .{ .blocks = &.{.{ .text = "hi" }} },
    });
    try testing.expect(
        std.mem.find(u8, turn_out.lines[0], "\"approvalsReviewer\":\"user\"") != null,
    );

    // Close + restart with resume must re-send initialize and then thread/resume with restrictions.
    _ = try adapter.encode(arena, .close);
    const restart_out = try adapter.encode(arena, .{
        .start = .{ .cwd = "/workspace", .model = "gpt-6-luna", .@"resume" = "thr-1" },
    });
    try testing.expectEqual(@as(usize, 1), restart_out.lines.len);
    try testing.expect(
        std.mem.find(u8, restart_out.lines[0], "\"method\":\"initialize\"") != null,
    );
    const reinit_out = try adapter.decode(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":5,\"result\":{\"userAgent\":\"codex/0.174.0\"}}",
    );
    const resume_line = reinit_out.lines[1];
    try testing.expect(std.mem.find(u8, resume_line, "\"method\":\"thread/resume\"") != null);
    try testing.expect(std.mem.find(u8, resume_line, "\"view_image\":false") != null);
    try testing.expect(std.mem.find(u8, resume_line, "\"plugins\":false") != null);
    try testing.expect(std.mem.find(u8, resume_line, "\"approvalsReviewer\":\"user\"") != null);
}

test "wire_codex: native turn/steer sends expectedTurnId and ignores non-steerable rejection" {
    var adapter = try CodexAdapter.init(testing.allocator, DEFAULT_TOOL_NAME);
    defer adapter.deinit();

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    _ = try adapter.encode(arena, .{ .start = .{ .cwd = "/repo", .model = "gpt-6.2-sol" } });
    _ = try adapter.decode(arena, "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"userAgent\":\"codex\"}}");
    _ = try adapter.decode(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"thread\":{\"id\":\"thr-s1\"}}}",
    );
    _ = try adapter.decode(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"data\":[{\"name\":\"ymir\"}]}}",
    );

    // Before a turn is active, steer produces no lines so Session falls back to steer_queue.
    const idle_steer = try adapter.encode(arena, .{
        .steer = .{ .blocks = &.{.{ .text = "wait" }} },
    });
    try testing.expectEqual(@as(usize, 0), idle_steer.lines.len);

    // Start turn and learn active_turn_id.
    _ = try adapter.encode(arena, .{ .prompt = .{ .blocks = &.{.{ .text = "start" }} } });
    _ = try adapter.decode(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":4,\"result\":{\"turn\":{\"id\":\"turn-7\"}}}",
    );

    // Mid-turn steer emits turn/steer with threadId, expectedTurnId, and input blocks.
    const steer_out = try adapter.encode(arena, .{
        .steer = .{ .blocks = &.{.{ .text = "focus on tests" }} },
    });
    try testing.expectEqual(@as(usize, 1), steer_out.lines.len);
    try testing.expect(std.mem.find(u8, steer_out.lines[0], "\"method\":\"turn/steer\"") != null);
    try testing.expect(std.mem.find(u8, steer_out.lines[0], "\"threadId\":\"thr-s1\"") != null);
    try testing.expect(
        std.mem.find(u8, steer_out.lines[0], "\"expectedTurnId\":\"turn-7\"") != null,
    );
    try testing.expect(
        std.mem.find(u8, steer_out.lines[0], "\"text\":\"focus on tests\"") != null,
    );

    // A rejected turn/steer (e.g. activeTurnNotSteerable) must not fail or end the active turn.
    const rej_out = try adapter.decode(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":5,\"error\":{\"code\":-32600,\"message\":\"not steerable\"}}",
    );
    try testing.expectEqual(@as(usize, 0), rej_out.events.len);
}

test "wire_codex: distinguishes hard usageLimitExceeded from transient 429 rate limits" {
    var adapter = try CodexAdapter.init(testing.allocator, DEFAULT_TOOL_NAME);
    defer adapter.deinit();

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    _ = try adapter.encode(arena, .{ .start = .{ .cwd = "/repo", .model = "gpt-6.2-sol" } });
    _ = try adapter.decode(arena, "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"userAgent\":\"codex\"}}");
    _ = try adapter.decode(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"thread\":{\"id\":\"thr-q1\"}}}",
    );
    _ = try adapter.decode(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"data\":[{\"name\":\"ymir\"}]}}",
    );
    _ = try adapter.encode(arena, .{ .prompt = .{ .blocks = &.{.{ .text = "go" }} } });
    _ = try adapter.decode(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":4,\"result\":{\"turn\":{\"id\":\"turn-1\"}}}",
    );

    // Transient 429 rateLimitExceeded must NOT emit a quota-rejected limit event.
    const rl_out = try adapter.decode(
        arena,
        "{\"jsonrpc\":\"2.0\",\"method\":\"error\",\"params\":{\"threadId\":\"thr-q1\"," ++
            "\"willRetry\":false,\"error\":{\"message\":\"HTTP 429 too many requests\"," ++
            "\"codexErrorInfo\":\"rateLimitExceeded\"}}}",
    );
    try testing.expectEqual(@as(usize, 1), rl_out.events.len);
    try testing.expectEqual(wire.ErrorClass.turn, rl_out.events[0].err.class);

    // Hard usageLimitExceeded emits a rejected limit event alongside turn_end error.
    const quota_out = try adapter.decode(
        arena,
        "{\"jsonrpc\":\"2.0\",\"method\":\"turn/completed\",\"params\":{\"threadId\":\"thr-q1\"," ++
            "\"turn\":{\"id\":\"turn-1\",\"status\":\"failed\",\"error\":{" ++
            "\"message\":\"Weekly quota reached\"," ++
            "\"codexErrorInfo\":\"usageLimitExceeded\"}}}}",
    );
    try testing.expectEqual(@as(usize, 2), quota_out.events.len);
    try testing.expectEqual(wire.LimitStatus.rejected, quota_out.events[0].limit.status);
    try testing.expectEqual(wire.TurnStop.@"error", quota_out.events[1].turn_end.stop);
}

test "wire_codex: item/completed mcpToolCall with image content blocks decodes cleanly" {
    var adapter = try CodexAdapter.init(testing.allocator, DEFAULT_TOOL_NAME);
    defer adapter.deinit();

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const out = try adapter.decode(
        arena,
        "{\"jsonrpc\":\"2.0\",\"method\":\"item/completed\",\"params\":{\"threadId\":\"thr-1\"," ++
            "\"item\":{\"type\":\"mcpToolCall\",\"id\":\"mc-1\",\"server\":\"ymir\",\"tool\":\"codemode\"," ++
            "\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"Attached images\"}," ++
            "{\"type\":\"image\",\"data\":\"iVBORw==\",\"mimeType\":\"image/png\"}]}}}}",
    );
    try testing.expectEqual(@as(usize, 0), out.events.len);
    try testing.expectEqual(@as(usize, 0), out.lines.len);
}
