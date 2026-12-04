//! The normalized provider types: one shape for every wire family.
//!
//! The agent loop builds a `Request` from `Message`s; a wire adapter turns it into body bytes
//! and turns the provider's stream frames back into `Event`s. Nothing here owns memory: the
//! strings are views that the caller keeps alive for the call.

const std = @import("std");

pub const Role = enum { user, assistant };

pub const Image = struct {
    media_type: []const u8,
    /// Base64 bytes.
    data: []const u8,
};

/// A part of a tool result: text or an image.
pub const ResultPart = union(enum) {
    text: []const u8,
    image: Image,
};

pub const ToolCall = struct {
    id: []const u8,
    name: []const u8,
    /// The arguments as JSON object text; empty means `{}`.
    args_json: []const u8,
    /// Live only, never saved or sent: why the streamed arguments were not JSON (the call
    /// does not run; the model gets this text), and what was decided about them (a key
    /// given twice). "" when nothing.
    args_error: []const u8 = "",
    args_note: []const u8 = "",
};

pub const NestedOp = @import("../codemode/NestedOp.zig");

pub const ToolResult = struct {
    ops: []const NestedOp = &.{},
    ops_dropped: u32 = 0,

    call_id: []const u8,
    parts: []const ResultPart,
    is_error: bool = false,
    /// JSON metadata for the transcript only. Not sent to the provider.
    details: []const u8 = "",
    /// The answer boundary for a result already complete when the answer was saved.
    completed_ms: ?i64 = null,
    /// Nested codemode calls, for a fold after a restart. Not sent to the provider.
    script_calls: u32 = 0,
    /// The script's file calls that ran, as tool-call blocks. Not sent to the provider.
    file_calls: []const Block = &.{},
    /// The policy refused the call: it ran nothing. Not sent to the provider.
    refused: bool = false,
};

pub const Thinking = struct {
    text: []const u8,
    /// Kept as the bytes that came: Anthropic's signature, or the Responses reasoning item.
    /// Empty when the thinking came from a provider that does not sign it.
    signature: []const u8 = "",

    /// The wire that signed the thinking. A provider refuses a signature of another wire, so
    /// the history goes back with only the blocks of the wire it is sent to.
    pub const Signer = enum { none, anthropic, responses };

    /// A Responses reasoning item is a JSON object; an Anthropic signature is base64.
    pub fn signer(thinking: Thinking) Signer {
        const signature = std.mem.trim(u8, thinking.signature, " \t\r\n");
        if (signature.len == 0) return .none;
        return if (signature[0] == '{') .responses else .anthropic;
    }
};

pub const SkillProvenance = struct {
    action: Action,
    name: []const u8,

    pub const Action = enum { load, again };
};

pub const Block = union(enum) {
    text: []const u8,
    /// The wire sees ordinary text; the transcript and fold also keep its origin.
    skill_text: struct { text: []const u8, provenance: SkillProvenance },
    thinking: Thinking,
    redacted_thinking: []const u8,
    tool_call: ToolCall,
    tool_result: ToolResult,
    image: Image,

    pub fn wire_text(block: Block) Block {
        return if (block == .skill_text) .{ .text = block.skill_text.text } else block;
    }
};

/// Skill text from a folded row, in its original order in the session.
pub const FoldSkill = struct { row: i64, block: Block };

pub const Message = struct {
    role: Role,
    blocks: []const Block,
    /// The provider may cache through this message in the projected request.
    cache: bool = false,
};

/// Thinking is adaptive (the model decides) or off. Side calls (fold summary, plugin model,
/// advisor) send off. There is no level to pick.
pub const ThinkingMode = enum { adaptive, off };

/// Set only by the effort escalation; null sends no effort (the provider's default).
pub const Effort = enum { low, medium, high, xhigh };

/// Local guide classification from the registered tool. Never sent to the provider.
pub const GuideRole = enum { ordinary, plugin, mcp_read, mcp_write, mcp_idempotent };

pub const ToolSchema = struct {
    guide_role: GuideRole = .ordinary,
    name: []const u8,
    description: []const u8,
    /// JSON Schema object text, written as it is.
    schema: []const u8,
    /// The tool may go strict where the wire supports it and the schema allows it. Every tool
    /// may by default: the wire sends the first `STRICT_TOOLS_MAX` whose schema is strict as it
    /// is.
    strict: bool = true,
    /// Local dispatch identity when the offered name is an alias. Never sent on the wire.
    route_name: []const u8 = "",
};

/// The system text in two parts: the head is the same in every session (the cache
/// breakpoint goes after it); the tail differs per session.
pub const System = struct {
    head: []const u8 = "",
    tail: []const u8 = "",

    pub fn is_empty(system: System) bool {
        return system.head.len == 0 and system.tail.len == 0;
    }
};

pub const Request = struct {
    /// The provider's model id (no `provider/` part).
    model: []const u8,
    system: System = .{},
    messages: []const Message = &.{},
    tools: []const ToolSchema = &.{},
    /// Null takes the wire's default.
    max_output: ?u32 = null,
    thinking: ThinkingMode = .adaptive,
    effort: ?Effort = null,
    /// Indices of messages that get a cache breakpoint after them (explicit-cache wires use
    /// at most `CACHE_MARKS_MAX`).
    cache_marks: []const u32 = &.{},
    /// The breakpoints live one hour (a long session).
    cache_long: bool = false,
    /// The session key: implicit-cache wires route one key to one cache.
    cache_key: []const u8 = "",
};

/// The most message breakpoints a request sets (the last block takes one more).
pub const CACHE_MARKS_MAX: u32 = 2;

/// Which usage fields the provider reported (a missing field differs from zero).
pub const Reported = packed struct(u8) {
    input: bool = false,
    output: bool = false,
    cache_read: bool = false,
    cache_write: bool = false,
    _: u4 = 0,
};

/// Wall-clock anchor plus offsets from one monotonic clock; independent of clock corrections.
pub const RequestTime = struct {
    request_start_ms: i64,
    request_end_ms: i64,
    first_token_ms: ?i64,
};

pub const RequestKind = enum { answer, fold, ping };

/// Token counts of one call. `input` never includes cached tokens on any wire, so spend and
/// the cache ratio use one formula.
pub const Usage = struct {
    input: u64 = 0,
    output: u64 = 0,
    cache_read: u64 = 0,
    cache_write: u64 = 0,
    /// Of `cache_write`, the tokens written with a one hour lifetime.
    cache_write_1h: u64 = 0,
    /// The provider's own cost in US$, when it reports one.
    cost: ?f64 = null,
    reported: Reported = .{},
};

pub const StopReason = enum { end_turn, tool_use, length, cancelled };

/// What a failed request is: how the call goes on. The tag names are the `cause` of the
/// retry events and of the failed answer's error.
pub const FailClass = enum {
    /// A passing failure: sent again after a backoff.
    transient,
    /// A refused login: a host-managed login is renewed once a series, then sent again.
    auth,
    /// A usage limit: the call stops and says when it resets.
    quota,
    /// The request or the setup is wrong: the call stops.
    permanent,
};

// Anthropic returns a 429 with this message for a model that needs paid usage credits.
pub const MODEL_CREDITS_REQUIRED = "Usage credits are required for this model.";

pub const Failure = struct {
    class: FailClass,
    /// The provider's text; it stays first in every text made from it.
    message: []const u8,
    /// The HTTP status; 0: no response head.
    status: u16 = 0,
    /// The server's retry-after in milliseconds; 0: none.
    wait_ms: u32 = 0,
    /// A usage limit's reset in Unix milliseconds; 0: unknown.
    reset_ms: i64 = 0,
};

/// The call sends the failed request again after `delay_ms`.
pub const Retry = struct {
    /// The retry's number in its series, from 1.
    attempt: u32,
    /// The series' limit of retries for this class.
    max: u32,
    delay_ms: u32,
    class: FailClass,
    /// The failure that the retry answers.
    message: []const u8,
};

/// A series of retries ended: the request went through, or the last failure stopped it.
pub const RetryEnd = struct {
    success: bool,
    /// The retries the series spent.
    attempt: u32,
    /// The last failure's class; with `success`, the class of the failures before it.
    class: FailClass,
    /// A usage limit's reset in Unix milliseconds; 0: unknown or none.
    reset_ms: i64 = 0,
    /// The last failure's text; empty with `success`.
    message: []const u8 = "",
};

pub const ToolStart = struct {
    index: u32,
    id: []const u8,
    name: []const u8,
};

pub const ToolArgs = struct {
    index: u32,
    text: []const u8,
};

/// One normalized stream event. Strings are views valid until the parser's next call.
pub const Event = union(enum) {
    text_delta: []const u8,
    /// A new thinking block starts (its signature stays apart from the one before).
    thinking_start,
    thinking_delta: []const u8,
    signature: []const u8,
    redacted_thinking: []const u8,
    tool_start: ToolStart,
    tool_args_delta: ToolArgs,
    /// The final argument text of a call, once.
    tool_end: ToolArgs,
    usage: Usage,
    stop: StopReason,
    @"error": Failure,
    /// The call waits, then sends the request again.
    retry_start: Retry,
    /// The call's series of retries ended.
    retry_end: RetryEnd,

    /// Text, thinking or a tool call: the caller has seen part of an answer.
    pub fn is_content(event: Event) bool {
        return switch (event) {
            .text_delta, .thinking_start, .thinking_delta, .signature, .redacted_thinking => true,
            .tool_start, .tool_args_delta, .tool_end => true,
            .usage, .stop, .@"error", .retry_start, .retry_end => false,
        };
    }

    /// One line of text for tests and replays: the kind and its fields.
    pub fn format(event: Event, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const codec = @import("../wire/codec.zig");
        try w.writeAll(@tagName(event));
        switch (event) {
            .thinking_start => {},
            .text_delta, .thinking_delta, .signature, .redacted_thinking => |text| {
                try w.writeByte(' ');
                try codec.write_string(w, text);
            },
            .tool_start => |start| {
                try w.print(" {d} ", .{start.index});
                try codec.write_string(w, start.id);
                try w.writeByte(' ');
                try codec.write_string(w, start.name);
            },
            .tool_args_delta, .tool_end => |args| {
                try w.print(" {d} ", .{args.index});
                try codec.write_string(w, args.text);
            },
            .usage => |usage| {
                try w.print(" input={d} output={d} cache_read={d} cache_write={d} " ++
                    "cache_write_1h={d}", .{
                    usage.input,
                    usage.output,
                    usage.cache_read,
                    usage.cache_write,
                    usage.cache_write_1h,
                });
                if (usage.cost) |cost| try w.print(" cost={d}", .{cost});
            },
            .stop => |reason| try w.print(" {t}", .{reason}),
            .@"error" => |failure| {
                try w.print(" {t} ", .{failure.class});
                try codec.write_string(w, failure.message);
            },
            .retry_start => |retry| {
                try w.print(" {d}/{d} {d}ms {t} ", .{
                    retry.attempt,
                    retry.max,
                    retry.delay_ms,
                    retry.class,
                });
                try codec.write_string(w, retry.message);
            },
            .retry_end => |end| {
                try w.print(" {s} {d} {t}", .{
                    if (end.success) "ok" else "failed",
                    end.attempt,
                    end.class,
                });
                if (end.reset_ms > 0) try w.print(" reset={d}", .{end.reset_ms});
                if (end.message.len > 0) {
                    try w.writeByte(' ');
                    try codec.write_string(w, end.message);
                }
            },
        }
    }
};

/// The events of one frame go into a list with a fixed capacity.
pub const EVENTS_PER_FRAME_MAX: u32 = 64;
pub const EventList = std.ArrayList(Event);
