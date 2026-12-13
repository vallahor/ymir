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

/// The provider that produced an assistant message or receives a request.
pub const Provider = enum(u8) {
    /// Legacy message or fixture whose producing provider was not recorded.
    unrecorded,
    /// A custom or unrecognized provider id, disambiguated by `Producer.other_hash`.
    other,
    anthropic,
    claude_subscription,
    openai,
    openai_chatgpt,
    openai_codex,
    antigravity,
    codex,
    openrouter,
    google,
    deepseek,
    mistral,
    groq,
    cerebras,
    fireworks,
    together,
    xai,
    nvidia,
    vercel_ai_gateway,
    moonshotai,
    zai,
    zai_api,

    const MAP = std.StaticStringMap(Provider).initComptime(.{
        .{ "anthropic", .anthropic },
        .{ "claude-subscription", .claude_subscription },
        .{ "openai", .openai },
        .{ "openai-chatgpt", .openai_chatgpt },
        .{ "openai-codex", .openai_codex },
        .{ "antigravity", .antigravity },
        .{ "codex", .codex },
        .{ "openrouter", .openrouter },
        .{ "google", .google },
        .{ "deepseek", .deepseek },
        .{ "mistral", .mistral },
        .{ "groq", .groq },
        .{ "cerebras", .cerebras },
        .{ "fireworks", .fireworks },
        .{ "together", .together },
        .{ "xai", .xai },
        .{ "nvidia", .nvidia },
        .{ "vercel-ai-gateway", .vercel_ai_gateway },
        .{ "moonshotai", .moonshotai },
        .{ "zai", .zai },
        .{ "zai-api", .zai_api },
    });

    pub fn parse(id: []const u8) Provider {
        if (id.len == 0) return .unrecorded;
        return MAP.get(id) orelse .other;
    }
};

/// The model family that produced a thinking block or receives a request.
pub const ModelFamily = enum(u8) {
    unrecorded,
    other,
    claude_opus_5_5,
    claude_opus_5,
    claude_opus_4_8,
    claude_opus_4_7,
    claude_opus_4_6,
    claude_opus_4_5,
    claude_opus_4,
    claude_opus,
    claude_sonnet_5_5,
    claude_sonnet_5,
    claude_sonnet_4_6,
    claude_sonnet_4_5,
    claude_sonnet_4,
    claude_sonnet,
    claude_haiku_5_5,
    claude_haiku_5,
    claude_haiku_4_5,
    claude_haiku,
    claude_fable_5_2,
    claude_fable_5,
    claude_fable,
    claude_3_7_sonnet,
    claude_3_5_sonnet,
    claude_3_5_haiku,
    claude_3,
    gpt_6_2_astra,
    gpt_6_2_sol,
    gpt_6_2,
    gpt_6,
    gpt_5_4,
    gpt_5_3,
    gpt_5_2_codex,
    gpt_5_2,
    gpt_5_1_codex,
    gpt_5_1,
    gpt_5_codex,
    gpt_5_mini,
    gpt_5_nano,
    gpt_5,
    gpt_4,
    codex,
    o4_mini,
    o4,
    o3_pro,
    o3_mini,
    o3,
    o1_pro,
    o1_mini,
    o1,
    glm_5,
    glm_4,
    gemini_4,
    gemini_3,
    gemini_2,
    deepseek,
    kimi,
    grok,
    mistral,

    const Prefix = struct { prefix: []const u8, family: ModelFamily };
    // Ordered most-specific prefix first.
    const PREFIXES = [_]Prefix{
        .{ .prefix = "claude-opus-5-5", .family = .claude_opus_5_5 },
        .{ .prefix = "claude-opus-5", .family = .claude_opus_5 },
        .{ .prefix = "claude-opus-4-8", .family = .claude_opus_4_8 },
        .{ .prefix = "claude-opus-4-7", .family = .claude_opus_4_7 },
        .{ .prefix = "claude-opus-4-6", .family = .claude_opus_4_6 },
        .{ .prefix = "claude-opus-4-5", .family = .claude_opus_4_5 },
        .{ .prefix = "claude-opus-4", .family = .claude_opus_4 },
        .{ .prefix = "claude-opus-", .family = .claude_opus },
        .{ .prefix = "claude-sonnet-5-5", .family = .claude_sonnet_5_5 },
        .{ .prefix = "claude-sonnet-5", .family = .claude_sonnet_5 },
        .{ .prefix = "claude-sonnet-4-6", .family = .claude_sonnet_4_6 },
        .{ .prefix = "claude-sonnet-4-5", .family = .claude_sonnet_4_5 },
        .{ .prefix = "claude-sonnet-4", .family = .claude_sonnet_4 },
        .{ .prefix = "claude-sonnet-", .family = .claude_sonnet },
        .{ .prefix = "claude-haiku-5-5", .family = .claude_haiku_5_5 },
        .{ .prefix = "claude-haiku-5", .family = .claude_haiku_5 },
        .{ .prefix = "claude-haiku-4-5", .family = .claude_haiku_4_5 },
        .{ .prefix = "claude-haiku-", .family = .claude_haiku },
        .{ .prefix = "claude-fable-5-2", .family = .claude_fable_5_2 },
        .{ .prefix = "claude-fable-5", .family = .claude_fable_5 },
        .{ .prefix = "claude-fable-", .family = .claude_fable },
        .{ .prefix = "claude-3-7-sonnet", .family = .claude_3_7_sonnet },
        .{ .prefix = "claude-3-5-sonnet", .family = .claude_3_5_sonnet },
        .{ .prefix = "claude-3-5-haiku", .family = .claude_3_5_haiku },
        .{ .prefix = "claude-3-", .family = .claude_3 },
        .{ .prefix = "gpt-6.2-astra", .family = .gpt_6_2_astra },
        .{ .prefix = "gpt-6.2-sol", .family = .gpt_6_2_sol },
        .{ .prefix = "gpt-6.2", .family = .gpt_6_2 },
        .{ .prefix = "gpt-6", .family = .gpt_6 },
        .{ .prefix = "gpt-5.4", .family = .gpt_5_4 },
        .{ .prefix = "gpt-5.3", .family = .gpt_5_3 },
        .{ .prefix = "gpt-5.2-codex", .family = .gpt_5_2_codex },
        .{ .prefix = "gpt-5.2", .family = .gpt_5_2 },
        .{ .prefix = "gpt-5.1-codex", .family = .gpt_5_1_codex },
        .{ .prefix = "gpt-5.1", .family = .gpt_5_1 },
        .{ .prefix = "gpt-5-codex", .family = .gpt_5_codex },
        .{ .prefix = "gpt-5-mini", .family = .gpt_5_mini },
        .{ .prefix = "gpt-5-nano", .family = .gpt_5_nano },
        .{ .prefix = "gpt-5", .family = .gpt_5 },
        .{ .prefix = "gpt-4", .family = .gpt_4 },
        .{ .prefix = "codex-", .family = .codex },
        .{ .prefix = "o4-mini", .family = .o4_mini },
        .{ .prefix = "o4", .family = .o4 },
        .{ .prefix = "o3-pro", .family = .o3_pro },
        .{ .prefix = "o3-mini", .family = .o3_mini },
        .{ .prefix = "o3", .family = .o3 },
        .{ .prefix = "o1-pro", .family = .o1_pro },
        .{ .prefix = "o1-mini", .family = .o1_mini },
        .{ .prefix = "o1", .family = .o1 },
        .{ .prefix = "glm-5", .family = .glm_5 },
        .{ .prefix = "glm-4", .family = .glm_4 },
        .{ .prefix = "gemini-4", .family = .gemini_4 },
        .{ .prefix = "gemini-3", .family = .gemini_3 },
        .{ .prefix = "gemini-2", .family = .gemini_2 },
        .{ .prefix = "deepseek", .family = .deepseek },
        .{ .prefix = "kimi", .family = .kimi },
        .{ .prefix = "grok", .family = .grok },
        .{ .prefix = "mistral", .family = .mistral },
    };

    pub fn parse(model_id: []const u8) ModelFamily {
        if (model_id.len == 0) return .unrecorded;
        // Router model ids may carry a vendor prefix such as `anthropic/claude-opus-4-7`.
        const bare = if (std.mem.findLast(u8, model_id, "/")) |slash|
            model_id[slash + 1 ..]
        else
            model_id;
        if (bare.len == 0) return .unrecorded;
        for (PREFIXES) |entry| {
            if (std.ascii.startsWithIgnoreCase(bare, entry.prefix)) return entry.family;
        }
        return .other;
    }
};

/// The provider and model family of an assistant message or request target.
pub const Producer = struct {
    provider: Provider = .unrecorded,
    family: ModelFamily = .unrecorded,
    /// Disambiguates `.other` custom provider or model ids without storing strings.
    other_hash: u64 = 0,

    pub const unrecorded: Producer = .{};

    pub fn from_parts(provider_id: []const u8, model_id: []const u8) Producer {
        const provider = Provider.parse(provider_id);
        const family = ModelFamily.parse(model_id);
        var hash: u64 = 0;
        if (provider == .other or family == .other) {
            const p_part = if (provider == .other) provider_id else "";
            const m_part = if (family == .other) model_id else "";
            const seed = std.hash.XxHash3.hash(p_part.len, p_part);
            hash = std.hash.XxHash3.hash(seed ^ m_part.len, m_part);
        }
        return .{ .provider = provider, .family = family, .other_hash = hash };
    }

    /// Parses a transcript `"provider/model"` string; empty or without `/` is unrecorded.
    pub fn from_model(full: []const u8) Producer {
        const provider_id, const model_id = std.mem.cutScalar(u8, full, '/') orelse
            return .unrecorded;
        if (provider_id.len == 0 or model_id.len == 0) return .unrecorded;
        return from_parts(provider_id, model_id);
    }

    /// Whether thinking produced by `producer` can be sent back to `target`.
    /// Returns null when `producer` is unrecorded so the wire falls back to signature shape.
    pub fn matches_target(producer: Producer, target: Producer) ?bool {
        if (producer.provider == .unrecorded and producer.family == .unrecorded) return null;
        if (producer.provider == .unrecorded or target.provider == .unrecorded) return false;
        if (producer.family == .unrecorded or target.family == .unrecorded) return false;
        if (producer.provider != target.provider) return false;
        if (producer.family != target.family) return false;
        if (producer.provider == .other or producer.family == .other) {
            return producer.other_hash == target.other_hash;
        }
        return true;
    }

    /// True when `producer` matches `target`, or when `producer` was not recorded.
    pub fn compatible_for(producer: Producer, target: Producer) bool {
        return producer.matches_target(target) orelse true;
    }
};

pub const Message = struct {
    role: Role,
    blocks: []const Block,
    /// The provider may cache through this message in the projected request.
    cache: bool = false,
    /// The provider and model family that produced this assistant message.
    producer: Producer = .unrecorded,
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
    /// Omitted from direct provider tool schemas (e.g. provider-rejected MCP parameter names);
    /// stays callable through codemode (`mcp.<server>.<tool>{}`).
    codemode_only: bool = false,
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

const testing = std.testing;

test "providers types: Producer distinguishes providers, model families and custom ids" {
    const opus = Producer.from_model("anthropic/claude-opus-4-7");
    const opus_dated = Producer.from_parts("anthropic", "claude-opus-4-7-20260401");
    const sonnet = Producer.from_model("anthropic/claude-sonnet-4-6");
    const claude_sub = Producer.from_model("claude-subscription/claude-opus-4-7");
    const sol = Producer.from_model("openai-chatgpt/gpt-6.2-sol");
    const astra = Producer.from_model("openai-chatgpt/gpt-6.2-astra");
    const openai_sol = Producer.from_model("openai/gpt-6.2-sol");
    const custom_a = Producer.from_model("custom-proxy-a/model-x");
    const custom_a2 = Producer.from_parts("custom-proxy-a", "model-x");
    const custom_b = Producer.from_model("custom-proxy-b/model-x");
    const custom_a_other = Producer.from_model("custom-proxy-a/model-y");

    try testing.expectEqual(Provider.anthropic, opus.provider);
    try testing.expectEqual(ModelFamily.claude_opus_4_7, opus.family);
    try testing.expectEqual(@as(?bool, true), opus.matches_target(opus_dated));
    try testing.expectEqual(@as(?bool, false), opus.matches_target(sonnet));
    try testing.expectEqual(@as(?bool, false), opus.matches_target(claude_sub));
    try testing.expectEqual(@as(?bool, false), opus.matches_target(sol));
    try testing.expectEqual(@as(?bool, false), sol.matches_target(astra));
    try testing.expectEqual(@as(?bool, false), sol.matches_target(openai_sol));
    try testing.expectEqual(@as(?bool, true), custom_a.matches_target(custom_a2));
    try testing.expectEqual(@as(?bool, false), custom_a.matches_target(custom_b));
    try testing.expectEqual(@as(?bool, false), custom_a.matches_target(custom_a_other));
    try testing.expectEqual(@as(?bool, null), Producer.unrecorded.matches_target(opus));
    try testing.expectEqual(Producer.unrecorded, Producer.from_model("no-slash"));
}
