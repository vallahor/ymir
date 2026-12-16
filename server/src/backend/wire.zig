//! Layer 3 shared wire types: pure command, event, content block, and JSON helpers used by
//! every backend wire adapter (`wire_stream_json.zig`, `wire_acp.zig`) and by the layer 4
//! session engine (`session.zig`). No I/O happens here.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// Canonical Ymir tool name emitted in normalized events for a backend's codemode tool.
pub const CODEMODE_TOOL = "codemode";

/// One base64-encoded image block attached to a user prompt or steer.
pub const ImageBlock = struct {
    media_type: []const u8,
    data: []const u8,
};

/// One content block of a prompt or steer command.
pub const Block = union(enum) {
    text: []const u8,
    image: ImageBlock,
};

/// Parameters for starting (or opening a fresh session on) a backend wire adapter.
pub const StartCommand = struct {
    cwd: []const u8 = "",
    model: []const u8 = "",
    level: []const u8 = "",
    @"resume": []const u8 = "",
    client_name: []const u8 = "ymir",
    client_version: []const u8 = "0.1.0",
    rules_block: []const u8 = "",
};

/// Parameters for a user prompt or steer message.
pub const PromptCommand = struct {
    id: []const u8 = "",
    blocks: []const Block,
};

/// Parameters for switching the active model on a live backend session.
pub const SetModelCommand = struct {
    id: []const u8,
};

/// Parameters for switching the active thinking/effort level on a live backend session.
pub const SetLevelCommand = struct {
    level: []const u8,
};

/// Parameters for answering an open product permission request.
pub const PermissionAnswerCommand = struct {
    id: []const u8,
    allow: bool,
    message: []const u8 = "",
};

/// Closed set of normalized commands sent into a layer 3 wire adapter.
pub const Command = union(enum) {
    start: StartCommand,
    prompt: PromptCommand,
    steer: PromptCommand,
    cancel,
    set_model: SetModelCommand,
    set_level: SetLevelCommand,
    permission_answer: PermissionAnswerCommand,
    close,
};

/// One model option reported by a backend in `ready`.
pub const ModelOption = struct {
    id: []const u8,
    name: []const u8,
};

/// Closed set of stop reasons for a streamed assistant message.
pub const MessageStop = enum {
    stop,
    tool_use,
    length,
    other,
};

/// Closed set of terminal reasons for a turn.
pub const TurnStop = enum {
    end_turn,
    cancelled,
    length,
    @"error",
};

/// Closed set of error severities surfaced by a wire adapter.
pub const ErrorClass = enum {
    fatal,
    turn,
};

/// Closed set of permission option kinds offered by a product (ACP).
pub const PermissionOptionKind = enum {
    allow_once,
    allow_always,
    reject_once,
    reject_always,
    other,
};

/// One option offered by a product permission request.
pub const PermissionOption = struct {
    id: []const u8,
    kind: PermissionOptionKind,
};

/// Closed set of rate-limit event statuses reported by a product.
pub const LimitStatus = enum {
    allowed,
    allowed_warning,
    rejected,
    other,
};

pub const ReadyEvent = struct {
    session_id: []const u8,
    model: []const u8 = "",
    models: []const ModelOption = &.{},
    levels: []const []const u8 = &.{},
    level_config: []const u8 = "",
    system_prompt_applied: bool = false,
    mid_turn_steer: bool = false,
};

pub const ToolsSeenEvent = struct {
    names: []const []const u8,
};

pub const MessageEndEvent = struct {
    stop: MessageStop,
    usage: ?UsageEvent = null,
    model: []const u8 = "",
    ttft_ms: ?i64 = null,
};

pub const ToolStartEvent = struct {
    id: []const u8,
    name: []const u8,
    args: []const u8,
};

pub const ToolEndEvent = struct {
    id: []const u8,
    text: []const u8,
    is_error: bool = false,
};

pub const PermissionEvent = struct {
    id: []const u8,
    tool: []const u8,
    input: []const u8,
    options: []const PermissionOption = &.{},
};

/// Which usage fields a backend actually reported (absent/null differs from 0).
pub const UsageReported = bitpack struct(u8) {
    input: bool = false,
    output: bool = false,
    cache_read: bool = false,
    cache_write: bool = false,
    thought: bool = false,
    _: u3 = 0,
};

pub const UsageEvent = struct {
    input: u64 = 0,
    output: u64 = 0,
    cache_read: u64 = 0,
    cache_write: u64 = 0,
    cache_write_1h: u64 = 0,
    thought: u64 = 0,
    cost: f64 = 0,
    reported: UsageReported = .{},

    pub fn any_reported(u: UsageEvent) bool {
        return u.reported.input or u.reported.output or u.reported.cache_read or
            u.reported.cache_write or u.reported.thought;
    }
};

pub const ContextEvent = struct {
    used: u64 = 0,
    size: u64 = 0,
};

pub const TurnEndEvent = struct {
    stop: TurnStop,
    message: []const u8 = "",
};

pub const LimitEvent = struct {
    text: []const u8,
    resets_at: i64 = 0,
    status: LimitStatus = .other,
};

pub const AuthRequiredEvent = struct {
    url: []const u8 = "",
    hint: []const u8 = "",
    waiting: bool = false,
};

pub const ErrorEvent = struct {
    class: ErrorClass,
    message: []const u8,
};

pub const RestartNeededEvent = struct {
    why: []const u8,
};

/// Closed set of normalized events produced by a layer 3 wire adapter.
pub const Event = union(enum) {
    ready: ReadyEvent,
    tools_seen: ToolsSeenEvent,
    request_start,
    text_delta: []const u8,
    thinking_delta: []const u8,
    message_end: MessageEndEvent,
    tool_start: ToolStartEvent,
    tool_end: ToolEndEvent,
    permission: PermissionEvent,
    usage: UsageEvent,
    context: ContextEvent,
    turn_end: TurnEndEvent,
    limit: LimitEvent,
    auth_required: AuthRequiredEvent,
    err: ErrorEvent,
    restart_needed: RestartNeededEvent,
};

/// Output of `encode(command)` or `decode(line)`. Slices are allocated in the caller's arena.
pub const Output = struct {
    lines: []const []const u8 = &.{},
    events: []const Event = &.{},
};

/// Writes `value` as a JSON string literal (including enclosing double quotes) into `out`.
pub fn append_json_string(
    out: *std.ArrayList(u8),
    gpa: Allocator,
    value: []const u8,
) Allocator.Error!void {
    try out.append(gpa, '"');
    for (value) |ch| {
        switch (ch) {
            '"' => try out.appendSlice(gpa, "\\\""),
            '\\' => try out.appendSlice(gpa, "\\\\"),
            '\n' => try out.appendSlice(gpa, "\\n"),
            '\r' => try out.appendSlice(gpa, "\\r"),
            '\t' => try out.appendSlice(gpa, "\\t"),
            0x08 => try out.appendSlice(gpa, "\\b"),
            0x0c => try out.appendSlice(gpa, "\\f"),
            0x00...0x07, 0x0b, 0x0e...0x1f => {
                var esc: [6]u8 = undefined;
                const s = std.fmt.bufPrint(&esc, "\\u{x:0>4}", .{ch}) catch unreachable;
                try out.appendSlice(gpa, s);
            },
            else => try out.append(gpa, ch),
        }
    }
    try out.append(gpa, '"');
}

/// Serializes an arbitrary `std.json.Value` to compact JSON bytes in `arena`.
pub fn stringify_json_value(arena: Allocator, value: std.json.Value) Allocator.Error![]u8 {
    return std.json.Stringify.valueAlloc(arena, value, .{});
}

/// Returns `obj.get(key)` when `value` is a JSON object, else null.
pub fn json_field(value: ?std.json.Value, key: []const u8) ?std.json.Value {
    const v = value orelse return null;
    if (v != .object) return null;
    return v.object.get(key);
}

/// Extracts a string field from `value` or returns `""`.
pub fn json_str(value: ?std.json.Value, key: []const u8) []const u8 {
    const f = json_field(value, key) orelse return "";
    return switch (f) {
        .string => |s| s,
        else => "",
    };
}

/// Extracts a boolean field from `value` or returns `false`.
pub fn json_bool(value: ?std.json.Value, key: []const u8) bool {
    const f = json_field(value, key) orelse return false;
    return switch (f) {
        .bool => |b| b,
        else => false,
    };
}

/// Extracts a non-negative integer field from `value`, or null when missing/non-numeric.
pub fn json_optional_u64(value: ?std.json.Value, key: []const u8) ?u64 {
    const f = json_field(value, key) orelse return null;
    return switch (f) {
        .integer => |n| if (n >= 0) @intCast(n) else 0,
        .float => |n| if (std.math.isFinite(n) and n >= 0) @intFromFloat(n) else null,
        else => null,
    };
}

/// Extracts a signed integer field from `value`, or null when missing/non-numeric.
pub fn json_optional_i64(value: ?std.json.Value, key: []const u8) ?i64 {
    const f = json_field(value, key) orelse return null;
    return switch (f) {
        .integer => |n| n,
        .float => |n| if (std.math.isFinite(n)) @intFromFloat(n) else null,
        else => null,
    };
}

/// Extracts a non-negative integer field from `value` or returns `0`.
pub fn json_u64(value: ?std.json.Value, key: []const u8) u64 {
    return json_optional_u64(value, key) orelse 0;
}

/// Extracts a signed integer field from `value` or returns `0`.
pub fn json_i64(value: ?std.json.Value, key: []const u8) i64 {
    return json_optional_i64(value, key) orelse 0;
}

/// Extracts a floating-point field from `value` or returns `0`.
pub fn json_f64(value: ?std.json.Value, key: []const u8) f64 {
    const f = json_field(value, key) orelse return 0;
    return switch (f) {
        .float => |n| n,
        .integer => |n| @floatFromInt(n),
        else => 0,
    };
}
