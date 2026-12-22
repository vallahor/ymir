//! The scripted agent's vocabulary: the agent event lines of a headless script (`agent {...}`)
//! and the command types of `agent-expect`. A line is decoded once, at parse, into `Event`;
//! its texts go to the list's byte store. JSON that the app shows as it is (a tool's arguments,
//! a response's data) stays JSON text.

const std = @import("std");

const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

/// The longest agent line.
pub const LINE_BYTES_MAX = 1 << 20;
/// The events of one script.
pub const EVENTS_MAX = 100_000;
/// The text bytes of the events of one script.
pub const BYTES_MAX = 64 << 20;
/// The options of a dialog, the entries of a queue.
pub const LIST_MAX = 256;
/// The distinct tool call ids of one script.
pub const CALLS_MAX = 4096;

/// A tool call id of the script, interned at decode: its index in `EventList.calls`.
pub const CallId = enum(u32) {
    none = std.math.maxInt(u32),
    _,

    pub fn index(id: CallId) u32 {
        assert(id != .none);
        return @backingInt(id);
    }
};

pub const Span = struct {
    start: u32 = 0,
    len: u32 = 0,

    pub const empty: Span = .{};
};

/// A range of the list's `strings`.
pub const Range = struct {
    start: u32 = 0,
    len: u32 = 0,
};

/// The commands the app sends an agent; `agent-expect` names one.
pub const CommandType = enum(u8) {
    prompt,
    steer,
    follow_up,
    abort,
    get_state,
    get_messages,
    get_commands,
    clear_queue,
    set_model,
    cycle_model,
    get_available_models,
    set_thinking,
    set_thinking_level,
    cycle_thinking_level,
    set_steering_mode,
    set_follow_up_mode,
    compact,
    set_auto_compaction,
    set_auto_retry,
    abort_retry,
    bash,
    abort_bash,
    get_session_stats,
    export_html,
    switch_session,
    fork,
    get_fork_messages,
    get_last_assistant_text,
    set_session_name,
    new_session,
    extension_ui_response,
    continuation,
};

pub fn command_type_of(word: []const u8) error{UnknownCommandType}!CommandType {
    return std.meta.stringToEnum(CommandType, word) orelse error.UnknownCommandType;
}

pub const Role = enum(u8) { user, assistant, custom, toolResult, bashExecution };

pub const StopReason = enum(u8) { none, stop, length, toolUse, @"error", aborted };

pub const UiMethod = enum(u8) {
    select,
    confirm,
    input,
    editor,
    notify,
    setStatus,
    setWidget,
    setTitle,
    set_editor_text,
};

pub const Message = struct {
    role: Role,
    /// The text parts, joined.
    text: Span = .empty,
    /// The thinking parts, joined.
    thinking: Span = .empty,
    stop: StopReason = .none,
    error_message: Span = .empty,
    /// A custom message's type and whether it shows.
    custom_type: Span = .empty,
    loaded_skill: Span = .empty,
    display: bool = true,
    /// `ymirNotice`: the agent's own message in the user role, not a prompt.
    notice: bool = false,
    /// The image parts as the wire `images` array (empty: none), as the host's user item
    /// carries them.
    images: Span = .empty,
    /// `ymirMentionOriginalBytes`: trusted byte length of the user's original prompt.
    mention_original_bytes: ?u64 = null,
};

pub const Tool = struct {
    call: CallId,
    parent: CallId = .none,
    name: Span = .empty,
    /// The arguments as JSON text.
    args: Span = .empty,
    /// The text of the result (an update's partial result, an end's result).
    text: Span = .empty,
    /// Unified diff patch from `result.details.patch`, when present.
    patch: Span = .empty,
    /// An end's `isError`; an update's or a status line's text is in `text`.
    failed: bool = false,
    /// An update's `x-ymir/lua_display` (a script's display) as JSON text.
    lua_display: Span = .empty,
    /// The executed structure of a native codemode run (`result.details.executed`).
    executed: Span = .empty,
};

/// The context use of a `get_session_stats` answer (`data.contextUsage`, `data.cost`).
pub const SessionStats = struct {
    /// Null: not measured, which differs from 0.
    context_tokens: ?i64 = null,
    context_window: i64 = 0,
    cost: ?f64 = null,
};

pub const Response = struct {
    command: CommandType,
    success: bool,
    message: Span = .empty,
    /// `data` as JSON text.
    data: Span = .empty,
    /// The id of the command it answers; empty: the fake's next answer to that command.
    id: Span = .empty,
    /// A `get_session_stats` answer's context use; null: the answer has none.
    stats: ?SessionStats = null,
};

pub const UiRequest = struct {
    id: Span,
    method: UiMethod,
    title: Span = .empty,
    message: Span = .empty,
    placeholder: Span = .empty,
    options: Range = .{},
    /// `notify`'s level.
    notify_type: Span = .empty,
    /// `notify`'s `keep`: a line of the run that stays in the timeline.
    keep: bool = false,
    /// `setStatus`'s key and text.
    status_key: Span = .empty,
    status_text: Span = .empty,
};

pub const Compaction = struct {
    reason: Span = .empty,
    summary: Span = .empty,
    tokens_before: i64 = 0,
    tokens_after: i64 = 0,
    aborted: bool = false,
    message: Span = .empty,
};

pub const Retry = struct {
    attempt: i64 = 0,
    attempts_max: i64 = 0,
    delay_ms: i64 = 0,
    message: Span = .empty,
    success: bool = false,
};

/// Optional per-turn cache usage attached to `agent_settled`.
pub const TurnUsage = struct {
    cache_read: i64 = 0,
    cache_write: i64 = 0,
};

/// One agent line.
pub const Event = union(enum) {
    agent_start,
    agent_end,
    agent_settled: TurnUsage,
    message_start: Message,
    /// A text delta of the assistant message.
    message_text: Span,
    /// A thinking delta of the assistant message.
    message_thinking: Span,
    message_end: Message,
    tool_start: Tool,
    tool_update: Tool,
    tool_status: Tool,
    tool_end: Tool,
    response: Response,
    ui_request: UiRequest,
    queue_update: struct { steering: Range, follow_up: Range },
    compaction_start: Compaction,
    compaction_end: Compaction,
    retry_start: Retry,
    retry_end: Retry,
    oracle: struct { asking: bool },
    oracle_end,
};

/// The `type` of a content part.
const PartKind = enum { text, thinking, image, toolCall };

/// The `type` of an `assistantMessageEvent`.
const DeltaKind = enum {
    start,
    text_start,
    text_delta,
    text_end,
    thinking_start,
    thinking_delta,
    thinking_end,
    toolcall_start,
    toolcall_delta,
    toolcall_end,
    done,
    @"error",
};

pub const EventType = enum {
    agent_start,
    agent_end,
    agent_settled,
    turn_start,
    turn_end,
    message_start,
    message_update,
    message_end,
    tool_execution_start,
    tool_execution_update,
    tool_execution_status,
    tool_execution_end,
    response,
    extension_ui_request,
    queue_update,
    compaction_start,
    compaction_end,
    auto_compaction_start,
    auto_compaction_end,
    auto_retry_start,
    auto_retry_end,
    oracle,
    oracle_end,
};

pub const DecodeError = error{
    OutOfMemory,
    BadAgentLine,
    UnknownEventType,
    UnknownCommandType,
    UnknownRole,
    UnknownUiMethod,
    AgentLineTooLarge,
    ScriptTooLarge,
};

/// The decoded events of a script and their texts.
pub const EventList = struct {
    events: std.MultiArrayList(Event) = .empty,
    bytes: std.ArrayList(u8) = .empty,
    strings: std.ArrayList(Span) = .empty,
    /// The text of each `CallId`.
    calls: std.ArrayList(Span) = .empty,

    pub const empty: EventList = .{};

    pub fn deinit(list: *EventList, gpa: Allocator) void {
        list.events.deinit(gpa);
        list.bytes.deinit(gpa);
        list.strings.deinit(gpa);
        list.calls.deinit(gpa);
        list.* = undefined;
    }

    pub fn len(list: *const EventList) u32 {
        return @intCast(list.events.len);
    }

    pub fn get(list: *const EventList, index: u32) Event {
        return list.events.get(index);
    }

    pub fn text(list: *const EventList, span: Span) []const u8 {
        assert(span.start + span.len <= list.bytes.items.len);
        return list.bytes.items[span.start..][0..span.len];
    }

    pub fn string(list: *const EventList, range: Range, index: u32) []const u8 {
        assert(index < range.len);
        return list.text(list.strings.items[range.start + index]);
    }

    pub fn call_text(list: *const EventList, id: CallId) []const u8 {
        return list.text(list.calls.items[id.index()]);
    }

    pub fn call_count(list: *const EventList) u32 {
        return @intCast(list.calls.items.len);
    }

    /// The id of a call id's text: the same text gets the same id. The edge of the script:
    /// the one place a call id is compared as text.
    fn intern(list: *EventList, gpa: Allocator, word: []const u8) DecodeError!CallId {
        if (word.len == 0) return .none;
        for (list.calls.items, 0..) |span, index| {
            if (std.mem.eql(u8, list.text(span), word)) {
                return @fromBackingInt(@as(u32, @intCast(index)));
            }
        }
        if (list.calls.items.len >= CALLS_MAX) return error.ScriptTooLarge;
        const span = try list.add(gpa, word);
        try list.calls.append(gpa, span);
        return @fromBackingInt(@as(u32, @intCast(list.calls.items.len - 1)));
    }

    fn add(list: *EventList, gpa: Allocator, bytes: []const u8) DecodeError!Span {
        if (bytes.len > BYTES_MAX - list.bytes.items.len) return error.ScriptTooLarge;
        const start: u32 = @intCast(list.bytes.items.len);
        try list.bytes.appendSlice(gpa, bytes);
        return .{ .start = start, .len = @intCast(bytes.len) };
    }
};

/// Decodes one agent line into `list`; returns its index.
pub fn decode_line(list: *EventList, gpa: Allocator, line: []const u8) DecodeError!u32 {
    if (line.len > LINE_BYTES_MAX) return error.AgentLineTooLarge;
    if (list.events.len >= EVENTS_MAX) return error.ScriptTooLarge;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = std.json.parseFromSliceLeaky(Value, arena, line, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.BadAgentLine,
    };
    const object = switch (root) {
        .object => |object| object,
        else => return error.BadAgentLine,
    };
    const kind = std.meta.stringToEnum(EventType, string_of(object.get("type"))) orelse
        return error.UnknownEventType;
    const decoder: Decoder = .{ .list = list, .gpa = gpa, .arena = arena };
    const event: Event = switch (kind) {
        .agent_start => .agent_start,
        .agent_end => .agent_end,
        .agent_settled => .{ .agent_settled = turn_usage_of(object.get("usage")) },
        // A turn inside a run: the app shows the run only.
        .turn_start, .turn_end => .{ .agent_settled = turn_usage_of(object.get("usage")) },
        .message_start, .message_end => message: {
            const value = object.get("message") orelse return error.BadAgentLine;
            const message = try decoder.message(value);
            if (kind == .message_start) break :message .{ .message_start = message };
            break :message .{ .message_end = message };
        },
        .message_update => update: {
            const inner = object_of(object.get("assistantMessageEvent")) orelse
                return error.BadAgentLine;
            const delta_kind = std.meta.stringToEnum(DeltaKind, string_of(inner.get("type"))) orelse
                return error.BadAgentLine;
            const delta = try decoder.add(string_of(inner.get("delta")));
            break :update switch (delta_kind) {
                .thinking_start, .thinking_delta, .thinking_end => .{ .message_thinking = delta },
                else => .{ .message_text = delta },
            };
        },
        .tool_execution_start => .{ .tool_start = try decoder.tool(object, "args") },
        .tool_execution_update => .{ .tool_update = try decoder.tool(object, "partialResult") },
        .tool_execution_status => .{ .tool_status = try decoder.tool(object, "status") },
        .tool_execution_end => .{ .tool_end = try decoder.tool(object, "result") },
        .response => .{ .response = .{
            .command = try command_type_of(string_of(object.get("command"))),
            .success = bool_of(object.get("success")),
            .message = try decoder.add(string_of(object.get("error"))),
            .data = try decoder.json(object.get("data")),
            .id = try decoder.add(string_of(object.get("id"))),
            .stats = stats_of(object.get("data")),
        } },
        .extension_ui_request => .{ .ui_request = .{
            .id = try decoder.add(string_of(object.get("id"))),
            .method = std.meta.stringToEnum(UiMethod, string_of(object.get("method"))) orelse
                return error.UnknownUiMethod,
            .title = try decoder.add(string_of(object.get("title"))),
            .message = try decoder.add(string_of(object.get("message"))),
            .placeholder = try decoder.add(string_of(object.get("placeholder"))),
            .options = try decoder.strings(object.get("options")),
            .notify_type = try decoder.add(string_of(object.get("notifyType"))),
            .keep = bool_of(object.get("keep")),
            .status_key = try decoder.add(string_of(object.get("statusKey"))),
            .status_text = try decoder.add(string_of(object.get("statusText"))),
        } },
        .queue_update => .{ .queue_update = .{
            .steering = try decoder.strings(object.get("steering")),
            .follow_up = try decoder.strings(object.get("followUp")),
        } },
        .compaction_start, .auto_compaction_start => .{ .compaction_start = .{
            .reason = try decoder.add(string_of(object.get("reason"))),
        } },
        .compaction_end, .auto_compaction_end => end: {
            const result = object_of(object.get("result"));
            break :end .{ .compaction_end = .{
                .reason = try decoder.add(string_of(object.get("reason"))),
                .summary = try decoder.add(
                    if (result) |item| string_of(item.get("summary")) else "",
                ),
                .tokens_before = if (result) |item| int_of(item.get("tokensBefore")) else 0,
                .tokens_after = if (result) |item| int_of(item.get("tokensAfter")) else 0,
                .aborted = bool_of(object.get("aborted")),
                .message = try decoder.add(string_of(object.get("errorMessage"))),
            } };
        },
        .auto_retry_start => .{ .retry_start = .{
            .attempt = int_of(object.get("attempt")),
            .attempts_max = int_of(object.get("maxAttempts")),
            .delay_ms = int_of(object.get("delayMs")),
            .message = try decoder.add(string_of(object.get("errorMessage"))),
        } },
        .auto_retry_end => .{ .retry_end = .{
            .attempt = int_of(object.get("attempt")),
            .success = bool_of(object.get("success")),
            .message = try decoder.add(string_of(object.get("finalError"))),
        } },
        .oracle => .{ .oracle = .{ .asking = bool_of(object.get("asking")) } },
        .oracle_end => .oracle_end,
    };
    const index: u32 = @intCast(list.events.len);
    try list.events.append(gpa, event);
    return index;
}

const Decoder = struct {
    list: *EventList,
    gpa: Allocator,
    arena: Allocator,

    fn add(decoder: Decoder, bytes: []const u8) DecodeError!Span {
        return decoder.list.add(decoder.gpa, bytes);
    }

    /// A JSON value as its text; empty for none.
    fn json(decoder: Decoder, value: ?Value) DecodeError!Span {
        const item = value orelse return .empty;
        if (item == .null) return .empty;
        var out: std.Io.Writer.Allocating = .init(decoder.arena);
        std.json.Stringify.value(item, .{}, &out.writer) catch return error.OutOfMemory;
        return decoder.add(out.written());
    }

    fn strings(decoder: Decoder, value: ?Value) DecodeError!Range {
        const array = switch (value orelse return .{}) {
            .array => |array| array,
            else => return .{},
        };
        if (array.items.len > LIST_MAX) return error.BadAgentLine;
        const start: u32 = @intCast(decoder.list.strings.items.len);
        for (array.items) |item| {
            const span = try decoder.add(switch (item) {
                .string => |text| text,
                // An option with a label (a dialog's rich option).
                .object => |object| string_of(object.get("label")),
                else => "",
            });
            try decoder.list.strings.append(decoder.gpa, span);
        }
        return .{ .start = start, .len = @intCast(array.items.len) };
    }

    /// The parts of a content (a string, or an array of parts) of `part_kind`, joined; the text
    /// of a part is in the field of its kind's name.
    fn content_text(decoder: Decoder, content: ?Value, part_kind: PartKind) DecodeError!Span {
        const value = content orelse return .empty;
        switch (value) {
            .string => |text| switch (part_kind) {
                .text => return decoder.add(text),
                else => return .empty,
            },
            .array => |array| {
                var out: std.ArrayList(u8) = .empty;
                for (array.items) |part| {
                    const object = object_of(part) orelse continue;
                    const type_name = string_of(object.get("type"));
                    const kind = std.meta.stringToEnum(PartKind, type_name) orelse
                        return error.BadAgentLine;
                    if (kind != part_kind) continue;
                    try out.appendSlice(decoder.arena, string_of(object.get(@tagName(part_kind))));
                }
                return decoder.add(out.items);
            },
            else => return .empty,
        }
    }

    /// The image parts of a content as the wire `images` JSON array; empty: none.
    fn content_images(decoder: Decoder, content: ?Value) DecodeError!Span {
        const value = content orelse return .empty;
        if (value != .array) return .empty;
        var out: std.Io.Writer.Allocating = .init(decoder.arena);
        const w = &out.writer;
        var count: u32 = 0;
        for (value.array.items) |part| {
            const object = object_of(part) orelse continue;
            const kind = std.meta.stringToEnum(PartKind, string_of(object.get("type"))) orelse
                return error.BadAgentLine;
            if (kind != .image) continue;
            const format = "{s}{{\"mime_type\":{f},\"base64\":{f}}}";
            w.print(format, .{
                if (count == 0) "[" else ",",
                std.json.fmt(string_of(object.get("mimeType")), .{}),
                std.json.fmt(string_of(object.get("data")), .{}),
            }) catch return error.OutOfMemory;
            count += 1;
        }
        if (count == 0) return .empty;
        w.writeByte(']') catch return error.OutOfMemory;
        return decoder.add(out.written());
    }

    fn message(decoder: Decoder, value: Value) DecodeError!Message {
        const object = object_of(value) orelse return error.BadAgentLine;
        const role = std.meta.stringToEnum(Role, string_of(object.get("role"))) orelse
            return error.UnknownRole;
        const content = object.get("content");
        const custom_type = string_of(object.get("customType"));
        const loaded_skill = skill_name(role, custom_type, object.get("details"));
        return .{
            .role = role,
            .text = try decoder.content_text(content, .text),
            .thinking = try decoder.content_text(content, .thinking),
            .stop = std.meta.stringToEnum(StopReason, string_of(object.get("stopReason"))) orelse
                .none,
            .error_message = try decoder.add(string_of(object.get("errorMessage"))),
            .custom_type = try decoder.add(custom_type),
            .loaded_skill = try decoder.add(loaded_skill),
            .display = if (object.get("display")) |shown| shown != .bool or shown.bool else true,
            .notice = bool_of(object.get("ymirNotice")),
            .images = try decoder.content_images(content),
            .mention_original_bytes = if (object.get("ymirMentionOriginalBytes")) |v|
                if (v == .integer and v.integer >= 0) @as(u64, @intCast(v.integer)) else null
            else
                null,
        };
    }

    fn skill_name(role: Role, custom_type: []const u8, details: ?Value) []const u8 {
        if (role != .custom) return "";
        if (!std.mem.eql(u8, custom_type, "ymir-skill")) return "";
        const fields = object_of(details orelse return "") orelse return "";
        return string_of(fields.get("name"));
    }

    /// A tool line; `field` holds its arguments (start), its result (update, end) or its
    /// status text.
    fn tool(
        decoder: Decoder,
        object: std.json.ObjectMap,
        comptime field: []const u8,
    ) DecodeError!Tool {
        const call = try decoder.list.intern(decoder.gpa, string_of(object.get("toolCallId")));
        if (call == .none) return error.BadAgentLine;
        var result: Tool = .{
            .call = call,
            .parent = try decoder.list.intern(
                decoder.gpa,
                string_of(object.get("parentToolCallId")),
            ),
            .name = try decoder.add(string_of(object.get("toolName"))),
            .failed = bool_of(object.get("isError")),
        };
        if (comptime std.mem.eql(u8, field, "args")) {
            result.args = try decoder.json(object.get("args"));
        } else if (comptime std.mem.eql(u8, field, "status")) {
            result.text = try decoder.add(string_of(object.get("status")));
        } else {
            const holder = object_of(object.get(field));
            if (holder) |item| {
                result.text = try decoder.content_text(item.get("content"), .text);
                if (object_of(item.get("details"))) |details| {
                    result.patch = try decoder.add(string_of(details.get("patch")));
                    result.executed = try decoder.add(string_of(details.get("executed")));
                }
            } else {
                result.text = .empty;
            }
            result.lua_display = try decoder.json(object.get("x-ymir/lua_display"));
        }
        return result;
    }
};

fn object_of(value: ?Value) ?std.json.ObjectMap {
    return switch (value orelse return null) {
        .object => |object| object,
        else => null,
    };
}

fn string_of(value: ?Value) []const u8 {
    return switch (value orelse return "") {
        .string => |text| text,
        else => "",
    };
}

fn bool_of(value: ?Value) bool {
    return switch (value orelse return false) {
        .bool => |flag| flag,
        else => false,
    };
}

/// The context use of a `get_session_stats` answer's data; null without `contextUsage`.
fn stats_of(data: ?Value) ?SessionStats {
    const fields = object_of(data) orelse return null;
    const usage = object_of(fields.get("contextUsage")) orelse return null;
    const tokens = usage.get("tokens") orelse Value.null;
    const cost: ?f64 = switch (fields.get("cost") orelse Value.null) {
        .integer => |number| @floatFromInt(number),
        .float => |number| number,
        else => null,
    };
    return .{
        .context_tokens = if (tokens == .integer and tokens.integer >= 0) tokens.integer else null,
        .context_window = switch (usage.get("contextWindow") orelse return null) {
            .integer => |window| window,
            else => return null,
        },
        .cost = cost,
    };
}

fn turn_usage_of(value: ?Value) TurnUsage {
    const obj = object_of(value) orelse return .{};
    return .{
        .cache_read = int_of(obj.get("cache_read") orelse obj.get("cacheRead")),
        .cache_write = int_of(obj.get("cache_write") orelse obj.get("cacheWrite")),
    };
}

fn int_of(value: ?Value) i64 {
    return switch (value orelse return 0) {
        .integer => |number| number,
        .float => |number| @intFromFloat(number),
        else => 0,
    };
}

/// Turns the script's agent events into the wire's session events: one `event` notification
/// line (JSON-RPC, as the host writes it) per wire event. The GUI reads these lines as it reads
/// the host's. Item ids are made here: `u1` a user message, `a1` an agent message, `r1` its
/// reasoning, `n1` a notice, `x1` a custom row, `k1` a compaction, `c<call>` a tool call.
pub const Translator = struct {
    turns: u32 = 0,
    turn_open: bool = false,
    users: u32 = 0,
    agents: u32 = 0,
    /// The bytes streamed into the open agent message and its reasoning.
    agent_open: bool = false,
    text_offset: u32 = 0,
    reasoning_open: bool = false,
    reasoning_offset: u32 = 0,
    notices: u32 = 0,
    customs: u32 = 0,
    compactions: u32 = 0,
    compaction_open: bool = false,
    /// The seq of the last `queue.updated`: the app drops a queue update with none.
    queue_seq: u32 = 0,
    /// The name, arguments and output of each call id, by `CallId`.
    tools: std.ArrayList(ToolState) = .empty,
    /// Skill markers of this session, in the script's string store.
    loaded_skills: std.ArrayList(Span) = .empty,
    pub const ToolState = struct {
        name: Span = .empty,
        args: Span = .empty,
        parent: CallId = .none,
    };

    pub fn deinit(translator: *Translator, gpa: Allocator) void {
        translator.tools.deinit(gpa);
        translator.loaded_skills.deinit(gpa);
        translator.* = undefined;
    }

    pub const Error = std.Io.Writer.Error || error{ OutOfMemory, TooManySkills };

    pub fn skill_loaded(
        translator: *const Translator,
        list: *const EventList,
        name: []const u8,
    ) bool {
        for (translator.loaded_skills.items) |skill| {
            if (std.mem.eql(u8, list.text(skill), name)) return true;
        }
        return false;
    }

    /// Writes the wire lines of event `index` of `list` for `session`.
    pub fn translate(
        translator: *Translator,
        gpa: Allocator,
        list: *const EventList,
        index: u32,
        session: []const u8,
        w: *std.Io.Writer,
    ) Error!void {
        if (translator.tools.items.len < list.calls.items.len) {
            const missing = list.calls.items.len - translator.tools.items.len;
            try translator.tools.appendNTimes(gpa, .{}, missing);
        }
        const line: Line = .{ .w = w, .session = session, .list = list, .translator = translator };
        switch (list.get(index)) {
            .agent_start => {
                translator.turns += 1;
                translator.turn_open = true;
                try line.begin(.@"turn.started", null);
                try w.print("{{\"id\":\"t{d}\",\"status\":\"running\"}}", .{translator.turns});
                try line.end();
                try line.session_status("running");
            },
            // A run can still retry or compact. Only settlement ends the turn.
            .agent_end => {},
            .agent_settled => |usage| {
                if (translator.turn_open) try translator.close_turn(line, "completed", usage);
                try line.session_status("idle");
            },
            .message_start, .message_end => |item| {
                const ended = list.get(index) == .message_end;
                if (!ended and item.loaded_skill.len > 0) {
                    const name = list.text(item.loaded_skill);
                    if (!translator.skill_loaded(list, name)) {
                        if (translator.loaded_skills.items.len == LIST_MAX) {
                            return error.TooManySkills;
                        }
                        try translator.loaded_skills.append(gpa, item.loaded_skill);
                    }
                }
                try translator.message(line, item, ended);
            },
            .message_text => |delta| {
                if (!translator.agent_open) try translator.open_agent(line);
                try line.begin(.@"item.delta", null);
                try w.print("{{\"item\":\"a{d}\",\"field\":\"text\"," ++
                    "\"offset\":{d},\"text\":{f}}}", .{
                    translator.agents,
                    translator.text_offset,
                    std.json.fmt(list.text(delta), .{}),
                });
                try line.end();
                translator.text_offset += delta.len;
            },
            .message_thinking => |delta| {
                if (!translator.agent_open) try translator.open_agent(line);
                if (!translator.reasoning_open) {
                    translator.reasoning_open = true;
                    translator.reasoning_offset = 0;
                    try line.item(.@"item.started", "r", translator.agents, "reasoning", "running");
                    try w.writeAll("{\"text\":\"\"}");
                    try line.end_item();
                }
                try line.begin(.@"item.delta", null);
                try w.print("{{\"item\":\"r{d}\",\"field\":\"text\"," ++
                    "\"offset\":{d},\"text\":{f}}}", .{
                    translator.agents,
                    translator.reasoning_offset,
                    std.json.fmt(list.text(delta), .{}),
                });
                try line.end();
                translator.reasoning_offset += delta.len;
            },
            .tool_start => |tool| {
                translator.tools.items[tool.call.index()] = .{
                    .name = tool.name,
                    .args = tool.args,
                    .parent = tool.parent,
                };
                try translator.tool_item(line, tool, .@"item.started", "running");
            },
            .tool_update => |tool| {
                // A script's display comes as its own update, as the server sends it.
                if (tool.lua_display.len > 0) {
                    try line.begin(.@"item.updated", null);
                    try w.print("{{\"item\":\"c{d}\",\"x-ymir/lua_display\":{s}}}", .{
                        tool.call.index(),
                        list.text(tool.lua_display),
                    });
                    try line.end();
                    return;
                }
                try translator.tool_item(line, tool, .@"item.started", "running");
            },
            .tool_status => |tool| {
                try line.begin(.@"item.updated", null);
                try w.print("{{\"item\":\"c{d}\",\"status_text\":{f}}}", .{
                    tool.call.index(),
                    std.json.fmt(list.text(tool.text), .{}),
                });
                try line.end();
            },
            .tool_end => |tool| {
                const status = if (tool.failed) "failed" else "completed";
                try translator.tool_item(line, tool, .@"item.completed", status);
            },
            .response => |response| {
                // The host reports an agent's stats as the session's stats.
                if (response.success) {
                    if (response.command != .get_session_stats) return;
                    const stats = response.stats orelse return;
                    try line.begin(.@"stats.updated", null);
                    try w.writeAll("{\"context_tokens\":");
                    if (stats.context_tokens) |tokens| {
                        try w.print("{d}", .{tokens});
                    } else {
                        try w.writeAll("null");
                    }
                    try w.print(",\"context_window\":{d}", .{stats.context_window});
                    if (stats.cost) |cost| try w.print(",\"cost\":{d}", .{cost});
                    try w.writeByte('}');
                    return line.end();
                }
                const text = if (response.message.len > 0)
                    list.text(response.message)
                else
                    "failed";
                try translator.notice(line, "error", text);
            },
            .ui_request => |request| try translator.ui_request(line, request),
            .queue_update => |queue| {
                try translator.queue_update(line, queue.steering, queue.follow_up);
            },
            .compaction_start, .compaction_end => |compaction| {
                const starting = list.get(index) == .compaction_start;
                if (!translator.compaction_open) translator.compactions += 1;
                translator.compaction_open = starting;
                const status = if (starting) "running" else if (compaction.aborted or
                    compaction.message.len != 0) "failed" else "completed";
                const kind: WireEvent = if (starting) .@"item.started" else .@"item.completed";
                try line.item(kind, "k", translator.compactions, "compaction", status);
                try w.print("{{\"summary\":{f},\"tokens_before\":{d},\"tokens_after\":{d}}}", .{
                    std.json.fmt(list.text(compaction.summary), .{}),
                    compaction.tokens_before,
                    compaction.tokens_after,
                });
                try line.end_item();
            },
            .retry_start => |retry| {
                var buffer: [NOTICE_BYTES_MAX]u8 = undefined;
                var text: std.Io.Writer = .fixed(&buffer);
                // A longer notice keeps what fits.
                text.print("Retrying in {d}s (attempt {d} of {d}): {s}", .{
                    @divFloor(retry.delay_ms, 1000),
                    retry.attempt,
                    retry.attempts_max,
                    list.text(retry.message),
                }) catch |err| switch (err) {
                    error.WriteFailed => {},
                };
                try translator.notice(line, "warning", text.buffered());
            },
            .retry_end => |retry| {
                if (!retry.success) try translator.notice(line, "error", list.text(retry.message));
            },
            .oracle, .oracle_end => {},
        }
    }

    /// The agent process ended: the open turn fails and a notice says why.
    pub fn exit(
        translator: *Translator,
        session: []const u8,
        list: *const EventList,
        code: i32,
        stderr: []const u8,
        w: *std.Io.Writer,
    ) Error!void {
        const line: Line = .{ .w = w, .session = session, .list = list, .translator = translator };
        // As the host: one status event ends the open turn, with no `turn.completed` before it.
        translator.turn_open = false;
        try line.begin(.@"status.updated", null);
        try w.print("{{\"busy\":false,\"x-ymir/exit\":{{\"code\":{d}}}}}", .{code});
        try line.end();
        var buffer: [NOTICE_BYTES_MAX]u8 = undefined;
        var text: std.Io.Writer = .fixed(&buffer);
        // A longer notice keeps what fits.
        const format = "The agent exited with code {d}: {s}";
        text.print(format, .{ code, stderr }) catch |err| switch (err) {
            error.WriteFailed => {},
        };
        try translator.notice(line, "error", text.buffered());
    }

    /// The host's answer to the app's `request/respond`.
    pub fn resolved(
        translator: *Translator,
        session: []const u8,
        list: *const EventList,
        request: []const u8,
        decision_json: []const u8,
        w: *std.Io.Writer,
    ) Error!void {
        const line: Line = .{ .w = w, .session = session, .list = list, .translator = translator };
        try line.begin(.@"request.resolved", null);
        const format = "{{\"request\":{f},\"decision\":{s}}}";
        try w.print(format, .{ std.json.fmt(request, .{}), decision_json });
        try line.end();
    }

    fn close_turn(
        translator: *Translator,
        line: Line,
        status: []const u8,
        usage: TurnUsage,
    ) Error!void {
        if (translator.agent_open) {
            translator.agent_open = false;
            translator.reasoning_open = false;
        }
        translator.turn_open = false;
        try line.begin(.@"turn.completed", null);
        if (usage.cache_read != 0 or usage.cache_write != 0) {
            try line.w.print(
                "{{\"status\":\"{s}\",\"usage\":{{\"cache_read\":{d},\"cache_write\":{d}}}}}",
                .{ status, usage.cache_read, usage.cache_write },
            );
        } else {
            try line.w.print("{{\"status\":\"{s}\"}}", .{status});
        }
        try line.end();
    }

    fn open_agent(translator: *Translator, line: Line) Error!void {
        translator.agents += 1;
        translator.agent_open = true;
        translator.text_offset = 0;
        translator.reasoning_open = false;
        try line.item(.@"item.started", "a", translator.agents, "agent_message", "running");
        try line.w.writeAll("{\"text\":\"\"}");
        try line.end_item();
    }

    fn message(translator: *Translator, line: Line, item: Message, ended: bool) Error!void {
        const list = line.list;
        const w = line.w;
        switch (item.role) {
            .user => {
                if (!ended) translator.users += 1;
                if (translator.users == 0) translator.users = 1;
                const count = translator.users;
                try line.item(.@"item.completed", "u", count, "user_message", "completed");
                try w.print("{{\"text\":{f},\"x-ymir/notice\":{}", .{
                    std.json.fmt(list.text(item.text), .{}),
                    item.notice,
                });
                if (item.images.len > 0) try w.print(",\"images\":{s}", .{list.text(item.images)});
                if (item.mention_original_bytes) |orig| {
                    try w.print(",\"x-ymir/mention-original-bytes\":{d}", .{orig});
                }
                try w.writeByte('}');
                try line.end_item();
            },
            .assistant => {
                if (!ended) return translator.open_agent(line);
                if (!translator.agent_open) {
                    translator.agents += 1;
                }
                translator.agent_open = false;
                if (translator.reasoning_open or item.thinking.len > 0) {
                    const count = translator.agents;
                    try line.item(.@"item.completed", "r", count, "reasoning", "completed");
                    try w.print("{{\"text\":{f}}}", .{std.json.fmt(list.text(item.thinking), .{})});
                    try line.end_item();
                    translator.reasoning_open = false;
                }
                const stop_error: []const u8 = switch (item.stop) {
                    .@"error" => list.text(item.error_message),
                    .aborted => if (item.error_message.len > 0)
                        list.text(item.error_message)
                    else
                        "Interrupted",
                    .length => if (item.error_message.len > 0)
                        list.text(item.error_message)
                    else
                        "Cut off: the model reached its output limit",
                    else => "",
                };
                const failed = item.stop == .@"error" or item.stop == .aborted or
                    item.stop == .length;
                try line.item(
                    .@"item.completed",
                    "a",
                    translator.agents,
                    "agent_message",
                    if (failed) "failed" else "completed",
                );
                try w.print("{{\"text\":{f},\"x-ymir/error\":{f}}}", .{
                    std.json.fmt(list.text(item.text), .{}),
                    std.json.fmt(stop_error, .{}),
                });
                try line.end_item();
            },
            .custom => {
                if (ended) return;
                translator.customs += 1;
                const count = translator.customs;
                try line.item(.@"item.completed", "x", count, "x-ymir/custom", "completed");
                try w.print("{{\"custom_type\":{f},\"display\":{},\"text\":{f}}}", .{
                    std.json.fmt(list.text(item.custom_type), .{}),
                    item.display,
                    std.json.fmt(list.text(item.text), .{}),
                });
                try line.end_item();
            },
            // The agent's own records of tool results: the tool rows show them.
            .toolResult, .bashExecution => {},
        }
    }

    fn tool_item(
        translator: *Translator,
        line: Line,
        tool: Tool,
        kind: WireEvent,
        status: []const u8,
    ) Error!void {
        const list = line.list;
        const w = line.w;
        const state = translator.tools.items[tool.call.index()];
        try line.item(kind, "c", tool.call.index(), "tool_call", status);
        const name = if (tool.name.len > 0) tool.name else state.name;
        try w.print("{{\"tool\":{f},\"x-ymir/call_id\":{f}", .{
            std.json.fmt(list.text(name), .{}),
            std.json.fmt(list.call_text(tool.call), .{}),
        });
        if (state.args.len > 0) try w.print(",\"args\":{s}", .{list.text(state.args)});
        if (state.parent != .none) try w.print(",\"parent\":\"c{d}\"", .{state.parent.index()});
        if (tool.failed) {
            try w.print(",\"error\":{f}", .{std.json.fmt(list.text(tool.text), .{})});
        } else if (tool.text.len > 0) {
            try w.print(",\"output\":{f}", .{std.json.fmt(list.text(tool.text), .{})});
        }
        if (tool.patch.len > 0) {
            try w.print(",\"result\":{{\"patch\":{f}}}", .{std.json.fmt(list.text(tool.patch), .{})});
        }
        if (tool.executed.len > 0) {
            try w.print(",\"executed\":{f}", .{std.json.fmt(list.text(tool.executed), .{})});
        }
        try w.writeAll("}");
        try line.end_item();
    }

    /// The agent's pending messages as the host's queue: the steers, then the follow-ups.
    fn queue_update(
        translator: *Translator,
        line: Line,
        steering: Range,
        follow_up: Range,
    ) Error!void {
        translator.queue_seq += 1;
        const w = line.w;
        try w.print("{{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{{\"session\":{f}," ++
            "\"type\":\"queue.updated\",\"seq\":{d},\"data\":[", .{
            std.json.fmt(line.session, .{}),
            translator.queue_seq,
        });
        const Part = struct { range: Range, mode: []const u8, prefix: u8 };
        const parts = [_]Part{
            .{ .range = steering, .mode = "steer", .prefix = 's' },
            .{ .range = follow_up, .mode = "queue", .prefix = 'f' },
        };
        var first = true;
        for (parts) |part| {
            for (0..part.range.len) |index| {
                if (!first) try w.writeByte(',');
                first = false;
                const text = line.list.string(part.range, @intCast(index));
                try w.print("{{\"id\":\"{c}{d}\",\"text\":{f},\"mode\":\"{s}\"}}", .{
                    part.prefix,
                    index + 1,
                    std.json.fmt(text, .{}),
                    part.mode,
                });
            }
        }
        try w.writeAll("]}}\n");
    }

    fn notice(translator: *Translator, line: Line, level: []const u8, text: []const u8) Error!void {
        translator.notices += 1;
        try line.item(.@"item.completed", "n", translator.notices, "notice", "completed");
        try line.w.print("{{\"level\":\"{s}\",\"text\":{f}}}", .{ level, std.json.fmt(text, .{}) });
        try line.end_item();
    }

    fn ui_request(translator: *Translator, line: Line, request: UiRequest) Error!void {
        const list = line.list;
        const w = line.w;
        const kind: []const u8 = switch (request.method) {
            .select => "select",
            .confirm => "confirm",
            .input => "input",
            .editor => "editor",
            .notify => {
                const level = list.text(request.notify_type);
                const known = std.meta.stringToEnum(NotifyLevel, level) orelse .info;
                const text = list.text(request.message);
                // A kept line and a security decision stay in the timeline; any other
                // notify shows only above the composer, as a status line.
                const stays = request.keep or std.mem.startsWith(u8, text, "blocked: ") or
                    std.mem.startsWith(u8, text, "allowed once: ");
                if (stays) return translator.notice(line, @tagName(known), text);
                try line.begin(.@"status.updated", null);
                try w.print("{{\"busy\":{},\"status_line\":{f},\"x-ymir/level\":\"{s}\"}}", .{
                    translator.turn_open,
                    std.json.fmt(text, .{}),
                    @tagName(known),
                });
                return line.end();
            },
            .setTitle => {
                try line.begin(.@"session.updated", null);
                try w.print("{{\"title\":{f}}}", .{std.json.fmt(list.text(request.title), .{})});
                return line.end();
            },
            .setStatus, .setWidget, .set_editor_text => return,
        };
        try line.begin(.@"request.opened", null);
        try w.print("{{\"request\":{f},\"session\":{f},\"kind\":\"{s}\"," ++
            "\"title\":{f},\"message\":{f},\"options\":[", .{
            std.json.fmt(list.text(request.id), .{}),
            std.json.fmt(line.session, .{}),
            kind,
            std.json.fmt(list.text(request.title), .{}),
            std.json.fmt(list.text(request.message), .{}),
        });
        for (0..request.options.len) |option| {
            if (option > 0) try w.writeByte(',');
            const value = list.string(request.options, @intCast(option));
            try w.print("{f}", .{std.json.fmt(value, .{})});
        }
        try w.writeAll("]}");
        try line.end();
    }
};

const NotifyLevel = enum { info, warning, @"error" };

/// The longest notice the translator makes from its parts.
const NOTICE_BYTES_MAX = 1024;

/// The wire event types the translator writes.
const WireEvent = enum {
    @"session.updated",
    @"turn.started",
    @"turn.completed",
    @"item.started",
    @"item.delta",
    @"item.updated",
    @"item.completed",
    @"request.opened",
    @"request.resolved",
    @"status.updated",
    @"stats.updated",
};

/// One notification line in the making.
const Line = struct {
    w: *std.Io.Writer,
    session: []const u8,
    list: *const EventList,
    translator: *const Translator,

    fn begin(line: Line, kind: WireEvent, item_id: ?[]const u8) std.Io.Writer.Error!void {
        try line.w.print("{{\"jsonrpc\":\"2.0\",\"method\":\"event\"," ++
            "\"params\":{{\"session\":{f},\"type\":\"{s}\"", .{
            std.json.fmt(line.session, .{}),
            @tagName(kind),
        });
        if (line.translator.turns > 0) {
            try line.w.print(",\"turn\":\"t{d}\"", .{line.translator.turns});
        }
        if (item_id) |id| try line.w.print(",\"item\":\"{s}\"", .{id});
        try line.w.writeAll(",\"data\":");
    }

    fn end(line: Line) std.Io.Writer.Error!void {
        try line.w.writeAll("}}\n");
    }

    fn session_status(line: Line, status: []const u8) std.Io.Writer.Error!void {
        try line.begin(.@"session.updated", null);
        try line.w.print("{{\"status\":\"{s}\"}}", .{status});
        try line.end();
    }

    /// The head of an item event: the item's id, kind and status, then its `data` follows.
    fn item(
        line: Line,
        kind: WireEvent,
        prefix: []const u8,
        number: u32,
        item_kind: []const u8,
        status: []const u8,
    ) std.Io.Writer.Error!void {
        // The event names its item, as the host's do: a live notice finds its row by it.
        var id_buffer: [32]u8 = undefined;
        const id = std.mem.print(&id_buffer, "{s}{d}", .{ prefix, number }) catch
            return error.WriteFailed;
        try line.begin(kind, id);
        try line.w.print("{{\"id\":\"{s}\",\"kind\":\"{s}\",\"status\":\"{s}\"", .{
            id,
            item_kind,
            status,
        });
        if (line.translator.turns > 0) {
            try line.w.print(",\"turn\":\"t{d}\"", .{line.translator.turns});
        }
        try line.w.writeAll(",\"data\":");
    }

    fn end_item(line: Line) std.Io.Writer.Error!void {
        try line.w.writeAll("}}}\n");
    }
};

test "headless agent: a turn becomes wire session events" {
    const gpa = std.testing.allocator;
    var list: EventList = .empty;
    defer list.deinit(gpa);
    const lines = [_][]const u8{
        \\{"type":"agent_start"}
        ,
        \\{"type":"message_start","message":{"role":"assistant","content":[]}}
        ,
        \\{"type":"message_update","assistantMessageEvent":{"type":"text_delta","delta":"Hi"}}
        ,
        \\{"type":"tool_execution_start","toolCallId":"t1","toolName":"bash","args":{"command":"ls"}}
        ,
        \\{"type":"tool_execution_end","toolCallId":"t1","toolName":"bash","result":{"content":[{"type":"text","text":"ok"}]},"isError":false}
        ,
        \\{"type":"agent_end"}
        ,
    };
    for (lines) |line| _ = try decode_line(&list, gpa, line);
    var translator: Translator = .{};
    defer translator.deinit(gpa);
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    for (0..list.len()) |index| {
        try translator.translate(gpa, &list, @intCast(index), "s_1", &out.writer);
    }
    const expected =
        \\{"jsonrpc":"2.0","method":"event","params":{"session":"s_1","type":"turn.started","turn":"t1","data":{"id":"t1","status":"running"}}}
        \\{"jsonrpc":"2.0","method":"event","params":{"session":"s_1","type":"session.updated","turn":"t1","data":{"status":"running"}}}
        \\{"jsonrpc":"2.0","method":"event","params":{"session":"s_1","type":"item.started","turn":"t1","item":"a1","data":{"id":"a1","kind":"agent_message","status":"running","turn":"t1","data":{"text":""}}}}
        \\{"jsonrpc":"2.0","method":"event","params":{"session":"s_1","type":"item.delta","turn":"t1","data":{"item":"a1","field":"text","offset":0,"text":"Hi"}}}
        \\{"jsonrpc":"2.0","method":"event","params":{"session":"s_1","type":"item.started","turn":"t1","item":"c0","data":{"id":"c0","kind":"tool_call","status":"running","turn":"t1","data":{"tool":"bash","x-ymir/call_id":"t1","args":{"command":"ls"}}}}}
        \\{"jsonrpc":"2.0","method":"event","params":{"session":"s_1","type":"item.completed","turn":"t1","item":"c0","data":{"id":"c0","kind":"tool_call","status":"completed","turn":"t1","data":{"tool":"bash","x-ymir/call_id":"t1","args":{"command":"ls"},"output":"ok"}}}}
    ;
    try std.testing.expectEqualStrings(expected ++ "\n", out.written());
    const settled = try decode_line(&list, gpa, "{\"type\":\"agent_settled\"}");
    try translator.translate(gpa, &list, settled, "s_1", &out.writer);
    const completion = "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{" ++
        "\"session\":\"s_1\",\"type\":\"turn.completed\",\"turn\":\"t1\"," ++
        "\"data\":{\"status\":\"completed\"}}}\n";
    const idle = "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{" ++
        "\"session\":\"s_1\",\"type\":\"session.updated\",\"turn\":\"t1\"," ++
        "\"data\":{\"status\":\"idle\"}}}\n";
    try std.testing.expectEqualStrings(expected ++ "\n" ++ completion ++ idle, out.written());
}

// reference: src/agent_core/lua_display.odin:83 (the agent line of a script's display:
// `tool_execution_update` with `x-ymir/lua_display`)
test "headless agent: a script's display becomes an item.updated of its tool" {
    const gpa = std.testing.allocator;
    var list: EventList = .empty;
    defer list.deinit(gpa);
    const lines = [_][]const u8{
        "{\"type\":\"tool_execution_start\",\"toolCallId\":\"t1\",\"toolName\":\"codemode\"," ++
            "\"args\":{\"code\":\"x=1\"}}",
        "{\"type\":\"tool_execution_update\",\"toolCallId\":\"t1\",\"toolName\":\"codemode\"," ++
            "\"x-ymir/lua_display\":{\"version\":1}}",
    };
    for (lines) |line| _ = try decode_line(&list, gpa, line);
    var translator: Translator = .{};
    defer translator.deinit(gpa);
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try translator.translate(gpa, &list, 0, "s_1", &out.writer);
    out.clearRetainingCapacity();
    try translator.translate(gpa, &list, 1, "s_1", &out.writer);
    const expected = "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"session\":\"s_1\"," ++
        "\"type\":\"item.updated\",\"data\":{\"item\":\"c0\"," ++
        "\"x-ymir/lua_display\":{\"version\":1}}}}\n";
    try std.testing.expectEqualStrings(expected, out.written());
}

// no reference test: the Odin agent sent its stats on its own; the scripts send pi's
// `get_session_stats` answer (`contextUsage`), which the host reports as `stats.updated`.
test "headless agent: a get_session_stats answer becomes the session's stats" {
    const gpa = std.testing.allocator;
    var list: EventList = .empty;
    defer list.deinit(gpa);
    const lines = [_][]const u8{
        "{\"type\":\"response\",\"command\":\"get_session_stats\",\"success\":true,\"data\":" ++
            "{\"contextUsage\":{\"tokens\":null,\"contextWindow\":500000,\"percent\":null}}}",
        "{\"type\":\"response\",\"command\":\"get_session_stats\",\"success\":true,\"data\":" ++
            "{\"cost\":0.5,\"contextUsage\":{\"tokens\":0,\"contextWindow\":500000}}}",
        "{\"type\":\"response\",\"command\":\"get_session_stats\",\"success\":true,\"data\":{}}",
        "{\"type\":\"response\",\"command\":\"get_state\",\"success\":true,\"data\":" ++
            "{\"contextUsage\":{\"tokens\":50,\"contextWindow\":500}}}",
        "{\"type\":\"response\",\"command\":\"get_session_stats\",\"success\":true,\"data\":" ++
            "{\"contextUsage\":{\"tokens\":\"bad\",\"contextWindow\":500000}}}",
    };
    for (lines) |line| _ = try decode_line(&list, gpa, line);
    var translator: Translator = .{};
    defer translator.deinit(gpa);
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const head = "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"session\":\"s_1\"," ++
        "\"type\":\"stats.updated\",\"data\":";
    const expected = [_][]const u8{
        head ++ "{\"context_tokens\":null,\"context_window\":500000}}}\n",
        head ++ "{\"context_tokens\":0,\"context_window\":500000,\"cost\":0.5}}}\n",
        "",
        "",
        head ++ "{\"context_tokens\":null,\"context_window\":500000}}}\n",
    };
    for (expected, 0..) |line, index| {
        out.clearRetainingCapacity();
        try translator.translate(gpa, &list, @intCast(index), "s_1", &out.writer);
        try std.testing.expectEqualStrings(line, out.written());
    }
}

// no reference test: the details of a native codemode run (`executed`) as the host's
// tool item carries them (wire `ToolCallData.executed`).
test "headless agent: a native run's executed structure reaches its tool item" {
    const gpa = std.testing.allocator;
    var list: EventList = .empty;
    defer list.deinit(gpa);
    _ = try decode_line(&list, gpa, "{\"type\":\"tool_execution_end\",\"toolCallId\":\"n1\"," ++
        "\"toolName\":\"codemode\",\"result\":{" ++
        "\"content\":[{\"type\":\"text\",\"text\":\"done\"}]," ++
        "\"details\":{\"engine\":\"native\",\"executed\":\"x = 1\\n\",\"calls\":1}}," ++
        "\"isError\":false}");
    var translator: Translator = .{};
    defer translator.deinit(gpa);
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try translator.translate(gpa, &list, 0, "s_1", &out.writer);
    const expected = "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"session\":\"s_1\"," ++
        "\"type\":\"item.completed\",\"item\":\"c0\"," ++
        "\"data\":{\"id\":\"c0\",\"kind\":\"tool_call\"," ++
        "\"status\":\"completed\",\"data\":{\"tool\":\"codemode\",\"x-ymir/call_id\":\"n1\"," ++
        "\"output\":\"done\",\"executed\":\"x = 1\\n\"}}}}\n";
    try std.testing.expectEqualStrings(expected, out.written());
}

test "headless agent: a skill marker loads a skill only in its own session" {
    const gpa = std.testing.allocator;
    var list: EventList = .empty;
    defer list.deinit(gpa);
    const marker = "{\"type\":\"message_start\",\"message\":{\"role\":\"custom\"," ++
        "\"customType\":\"ymir-skill\",\"display\":false,\"details\":{\"name\":\"pdf\"}}}";
    const event = try decode_line(&list, gpa, marker);
    var owner: Translator = .{};
    defer owner.deinit(gpa);
    var other: Translator = .{};
    defer other.deinit(gpa);
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try owner.translate(gpa, &list, event, "owner", &out.writer);
    try owner.translate(gpa, &list, event, "owner", &out.writer);
    try std.testing.expect(owner.skill_loaded(&list, "pdf"));
    try std.testing.expect(!owner.skill_loaded(&list, "tables"));
    try std.testing.expect(!other.skill_loaded(&list, "pdf"));
    try std.testing.expectEqual(1, owner.loaded_skills.items.len);
}

// no reference test: the headless agent is a capture fixture of this tree; the wire shape is
// `UserMessageData.images` (server/src/wire/protocol.zig:206-215).
test "headless agent: the image parts of a user message become the item's images" {
    const gpa = std.testing.allocator;
    var list: EventList = .empty;
    defer list.deinit(gpa);
    const line = "{\"type\":\"message_start\",\"message\":{\"role\":\"user\",\"content\":[" ++
        "{\"type\":\"text\",\"text\":\"see\"},{\"type\":\"image\",\"data\":\"AA\"," ++
        "\"mimeType\":\"image/png\"}]}}";
    const event = try decode_line(&list, gpa, line);
    try std.testing.expectEqualStrings(
        "[{\"mime_type\":\"image/png\",\"base64\":\"AA\"}]",
        list.text(list.get(event).message_start.images),
    );
    const plain = try decode_line(&list, gpa, "{\"type\":\"message_start\",\"message\":" ++
        "{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"no\"}]}}");
    try std.testing.expectEqual(0, list.get(plain).message_start.images.len);
}

test "headless agent: the lines of a turn decode into typed events" {
    const gpa = std.testing.allocator;
    var list: EventList = .empty;
    defer list.deinit(gpa);
    const lines = [_][]const u8{
        \\{"type":"agent_start"}
        ,
        \\{"type":"message_start","message":{"role":"user","content":[{"type":"text","text":"check it"}],"timestamp":1761700000000}}
        ,
        \\{"type":"message_update","assistantMessageEvent":{"type":"text_delta","delta":"Hello"}}
        ,
        \\{"type":"message_end","message":{"role":"assistant","content":[],"stopReason":"error","errorMessage":"boom"}}
        ,
        \\{"type":"tool_execution_end","toolCallId":"b1","toolName":"bash","result":{"content":[{"type":"text","text":"ok\n"}]},"isError":true}
        ,
        \\{"type":"response","command":"get_state","success":false,"error":"no"}
        ,
        \\{"type":"extension_ui_request","id":"s1","method":"select","title":"Pick","options":["Allow","Block"]}
        ,
        \\{"type":"queue_update","steering":["a"],"followUp":[]}
        ,
    };
    for (lines) |line| _ = try decode_line(&list, gpa, line);
    try std.testing.expectEqual(Event.agent_start, list.get(0));
    const user = list.get(1).message_start;
    try std.testing.expectEqual(Role.user, user.role);
    try std.testing.expectEqualStrings("check it", list.text(user.text));
    try std.testing.expectEqualStrings("Hello", list.text(list.get(2).message_text));
    const failed = list.get(3).message_end;
    try std.testing.expectEqual(StopReason.@"error", failed.stop);
    try std.testing.expectEqualStrings("boom", list.text(failed.error_message));
    const end = list.get(4).tool_end;
    try std.testing.expect(end.failed);
    try std.testing.expectEqualStrings("ok\n", list.text(end.text));
    try std.testing.expectEqual(CommandType.get_state, list.get(5).response.command);
    const request = list.get(6).ui_request;
    try std.testing.expectEqual(UiMethod.select, request.method);
    try std.testing.expectEqualStrings("Block", list.string(request.options, 1));
    try std.testing.expectEqual(1, list.get(7).queue_update.steering.len);
}

test "headless agent: an unknown type, role or method is an error at the edge" {
    const gpa = std.testing.allocator;
    var list: EventList = .empty;
    defer list.deinit(gpa);
    const later = decode_line(&list, gpa, "{\"type\":\"later\"}");
    try std.testing.expectError(error.UnknownEventType, later);
    try std.testing.expectError(error.UnknownRole, decode_line(&list, gpa,
        \\{"type":"message_start","message":{"role":"robot"}}
    ));
    try std.testing.expectError(error.UnknownUiMethod, decode_line(&list, gpa,
        \\{"type":"extension_ui_request","id":"a","method":"dance"}
    ));
    try std.testing.expectError(error.UnknownCommandType, decode_line(&list, gpa,
        \\{"type":"response","command":"launch","success":true}
    ));
    try std.testing.expectError(error.BadAgentLine, decode_line(&list, gpa, "not json"));
    // Reference events the Zig wire has no type for: an error, not a skipped line.
    try std.testing.expectError(error.UnknownEventType, decode_line(&list, gpa,
        \\{"type": "held", "count": 3}
    ));
    try std.testing.expectError(error.UnknownCommandType, decode_line(&list, gpa,
        \\{"type":"response","command":"get_payload","success":true}
    ));
    try std.testing.expectError(error.BadAgentLine, decode_line(&list, gpa,
        \\{"type":"message_update","assistantMessageEvent":{"type":"sparkle","delta":"x"}}
    ));
    try std.testing.expectError(error.BadAgentLine, decode_line(&list, gpa,
        \\{"type":"message_end","message":{"role":"assistant","content":[{"type":"audio"}]}}
    ));
    try std.testing.expectEqual(0, list.len());
}

test "headless agent: ymirMentionOriginalBytes translates to x-ymir/mention-original-bytes" {
    const gpa = std.testing.allocator;
    var list: EventList = .{};
    defer list.deinit(gpa);
    const line = "{\"type\":\"message_start\",\"message\":{\"role\":\"user\",\"content\":" ++
        "[{\"type\":\"text\",\"text\":\"Trusted @a.zig:f@ tail\"}]," ++
        "\"ymirMentionOriginalBytes\":22}}";
    _ = try decode_line(&list, gpa, line);
    var translator: Translator = .{};
    defer translator.deinit(gpa);
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try translator.translate(gpa, &list, 0, "s_1", &out.writer);
    try std.testing.expect(
        std.mem.find(u8, out.written(), "\"x-ymir/mention-original-bytes\":22") != null,
    );
}
