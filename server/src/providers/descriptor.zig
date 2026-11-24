//! Provider descriptors: data that names a provider's wire family, endpoint, auth, quirks and
//! capability flags. A new provider on a known wire is one more descriptor, not new code.

const std = @import("std");
const NATIVE_SUBSCRIPTION = @import("native_subscription").NATIVE_SUBSCRIPTION;
const assert = std.debug.assert;
const codec = @import("../wire/codec.zig");

pub const Wire = enum { anthropic, responses, chat, custom };

pub const Auth = enum {
    /// `x-api-key` with the user's key.
    api_key_header,
    /// `Authorization: Bearer` with the user's key.
    bearer,
    /// A host-managed login with renewal, sent as a bearer token.
    subscription,
    /// No credential (a local server).
    none,
};

/// Which models of a chat provider take images.
pub const Images = enum {
    all,
    none,
    /// GLM: only the vision models (`glm-4.5v`, `glm-5v-turbo`).
    glm_vision,
};

/// Named switches that the adapters read.
pub const Quirks = struct {
    /// GLM on the chat wire: `thinking` with `clear_thinking:false`, `tool_stream:true`,
    /// `reasoning_content` back in history, no effort levels.
    glm: bool = false,
    /// The chat output limit goes as `max_completion_tokens` (OpenAI), not `max_tokens`.
    completion_tokens_field: bool = false,
    /// OpenRouter's attribution headers.
    router_headers: bool = false,
    /// Responses: the session key also goes as the `session_id` header.
    session_header: bool = false,
    /// Responses: the body never carries `max_output_tokens`.
    no_max_output: bool = false,
    /// Responses: the model refuses `prompt_cache_key`.
    no_cache_key: bool = false,
    /// Responses over the ChatGPT login of a plugin: `OpenAI-Beta`, `originator` and
    /// `ChatGPT-Account-Id` (from the token).
    codex_headers: bool = false,
    images: Images = .all,
    /// A host-managed login whose refusal also comes as an expired-token text or an auth error
    /// code with another status than 401 (the ChatGPT login).
    login_refusal_text: bool = false,
    /// Anthropic over the Claude subscription login: the request comes as Claude Code's (its
    /// system block first, its tool names, `anthropic-beta`, `x-app` and `user-agent`).
    claude_code: bool = false,
};

/// Whether an effort change between two calls keeps the provider's prompt cache.
pub const CacheSafe = enum { yes, no, unknown, not_applicable };

pub const CacheMarks = enum { explicit, implicit };

/// Capability flags.
pub const Flags = struct {
    effort_levels: bool = true,
    thinking_in_history: bool = false,
    cache_marks: CacheMarks = .implicit,
    effort_cache_safe: CacheSafe = .unknown,
    /// The host may keep the prompt cache warm with ping calls.
    keepwarm: bool = false,
};

pub const Descriptor = struct {
    /// The `provider` part of `provider/model`.
    id: []const u8,
    /// The name a client shows; empty: the id.
    name: []const u8 = "",
    /// The endpoint base; the adapter appends its path.
    base_url: []const u8,
    auth: Auth,
    wire: Wire,
    /// The environment variable that holds the key ("" for none).
    key_env: []const u8 = "",
    quirks: Quirks = .{},
    flags: Flags = .{},
};

const CHAT_FLAGS: Flags = .{ .effort_cache_safe = .unknown };

/// The built-in providers: every official route that ymir's own agent calls over HTTP.
pub const BUILT_IN = [_]Descriptor{
    .{
        .id = "anthropic",
        .name = "Anthropic",
        .base_url = "https://api.anthropic.com/v1",
        .auth = .api_key_header,
        .wire = .anthropic,
        .key_env = "ANTHROPIC_API_KEY",
        .flags = .{
            .thinking_in_history = true,
            .cache_marks = .explicit,
            // A measured effort change re-wrote the cached messages on adaptive models; on
            // budget models a budget change invalidates the message breakpoints.
            .effort_cache_safe = .no,
            .keepwarm = true,
        },
    },
    .{
        .id = NATIVE_SUBSCRIPTION.id,
        .name = NATIVE_SUBSCRIPTION.name,
        .base_url = "https://api.anthropic.com/v1",
        .auth = .subscription,
        .wire = .anthropic,
        .key_env = NATIVE_SUBSCRIPTION.key_env,
        .quirks = .{ .claude_code = true },
        .flags = .{
            .thinking_in_history = true,
            .cache_marks = .explicit,
            .effort_cache_safe = .no,
            .keepwarm = true,
        },
    },
    .{
        .id = "openai-chatgpt",
        .name = "ChatGPT Subscription (direct API)",
        .base_url = "https://api.openai.com/v1",
        .auth = .subscription,
        .wire = .responses,
        .key_env = "CHATGPT_ACCESS_TOKEN",
        .quirks = .{ .session_header = true, .login_refusal_text = true },
        .flags = .{ .thinking_in_history = true, .effort_cache_safe = .yes },
    },
    .{
        .id = "openai",
        .name = "OpenAI",
        .base_url = "https://api.openai.com/v1",
        .auth = .bearer,
        .wire = .chat,
        .key_env = "OPENAI_API_KEY",
        .quirks = .{ .completion_tokens_field = true },
        .flags = .{ .effort_cache_safe = .yes },
    },
    chat(
        "openrouter",
        "OpenRouter",
        "https://openrouter.ai/api/v1",
        "OPENROUTER_API_KEY",
        .{ .router_headers = true },
    ),
    chat(
        "google",
        "Google AI Studio",
        "https://generativelanguage.googleapis.com/v1beta/openai",
        "GEMINI_API_KEY",
        .{},
    ),
    chat(
        "deepseek",
        "DeepSeek",
        "https://api.deepseek.com",
        "DEEPSEEK_API_KEY",
        .{ .images = .none },
    ),
    chat("mistral", "Mistral", "https://api.mistral.ai/v1", "MISTRAL_API_KEY", .{}),
    chat("groq", "Groq", "https://api.groq.com/openai/v1", "GROQ_API_KEY", .{}),
    chat("cerebras", "Cerebras", "https://api.cerebras.ai/v1", "CEREBRAS_API_KEY", .{}),
    chat(
        "fireworks",
        "Fireworks",
        "https://api.fireworks.ai/inference/v1",
        "FIREWORKS_API_KEY",
        .{},
    ),
    chat("together", "Together AI", "https://api.together.xyz/v1", "TOGETHER_API_KEY", .{}),
    chat("xai", "xAI", "https://api.x.ai/v1", "XAI_API_KEY", .{}),
    chat("nvidia", "NVIDIA", "https://integrate.api.nvidia.com/v1", "NVIDIA_API_KEY", .{}),
    chat(
        "vercel-ai-gateway",
        "Vercel AI Gateway",
        "https://ai-gateway.vercel.sh/v1",
        "AI_GATEWAY_API_KEY",
        .{},
    ),
    chat("moonshotai", "Moonshot", "https://api.moonshot.ai/v1", "MOONSHOT_API_KEY", .{}),
    glm("zai", "Z.ai Coding Plan", "https://api.z.ai/api/coding/paas/v4", "ZAI_API_KEY"),
    glm("zai-api", "Z.ai API", "https://api.z.ai/api/paas/v4", "ZAI_GENERAL_API_KEY"),
};

fn chat(
    id: []const u8,
    name: []const u8,
    base_url: []const u8,
    key_env: []const u8,
    quirks: Quirks,
) Descriptor {
    return .{
        .id = id,
        .name = name,
        .base_url = base_url,
        .auth = .bearer,
        .wire = .chat,
        .key_env = key_env,
        .quirks = quirks,
        .flags = CHAT_FLAGS,
    };
}

fn glm(id: []const u8, name: []const u8, base_url: []const u8, key_env: []const u8) Descriptor {
    return .{
        .id = id,
        .name = name,
        .base_url = base_url,
        .auth = .bearer,
        .wire = .chat,
        .key_env = key_env,
        .quirks = .{ .glm = true, .images = .glm_vision },
        .flags = .{
            .effort_levels = false,
            .thinking_in_history = true,
            .effort_cache_safe = .not_applicable,
        },
    };
}

/// A published model of a built-in provider.
pub const Listed = struct {
    /// The `id` of a built-in descriptor.
    provider: []const u8,
    id: []const u8,
    name: []const u8,
    window: u32,
};

/// The published models of the built-in providers. `model/list` shows them also when the key
/// is not set, so that a client can offer them and lead to the key. Not an entitlement check:
/// the provider checks access at the first request.
pub const CATALOG = [_]Listed{
    listed("anthropic", "claude-opus-5-5", "Claude Opus 5.5", 1_000_000),
    listed("anthropic", "claude-sonnet-5-5", "Claude Sonnet 5.5", 1_000_000),
    listed("anthropic", "claude-haiku-5-5", "Claude Haiku 5.5", 1_000_000),
    listed("anthropic", "claude-fable-5-2", "Claude Fable 5.2", 1_000_000),
    listed("anthropic", "claude-opus-4-7", "Claude Opus 4.7", 1_000_000),
    listed("anthropic", "claude-sonnet-4-6", "Claude Sonnet 4.6", 1_000_000),
    listed("anthropic", "claude-haiku-4-5", "Claude Haiku 4.5", 200_000),
    // The Claude subscription: its login may not list models, so the list is fixed.
    listed("claude-subscription", "claude-sonnet-4-6", "Claude Sonnet 4.6", 1_000_000),
    listed("claude-subscription", "claude-opus-4-6", "Claude Opus 4.6", 1_000_000),
    listed("claude-subscription", "claude-haiku-4-5", "Claude Haiku 4.5", 200_000),
    listed("claude-subscription", "claude-sonnet-5-5", "Claude Sonnet 5.5", 1_000_000),
    listed("claude-subscription", "claude-opus-5-5", "Claude Opus 5.5", 1_000_000),
    listed("claude-subscription", "claude-haiku-5-5", "Claude Haiku 5.5", 1_000_000),
    listed("claude-subscription", "claude-fable-5-2", "Claude Fable 5.2", 1_000_000),
    listed("claude-subscription", "claude-fable-5-1", "Claude Fable 5.1", 1_000_000),
    listed("claude-subscription", "claude-fable-5", "Claude Fable 5", 1_000_000),
    listed("claude-subscription", "claude-opus-5", "Claude Opus 5", 1_000_000),
    listed("claude-subscription", "claude-sonnet-5", "Claude Sonnet 5", 1_000_000),
    listed("claude-subscription", "claude-opus-4-8", "Claude Opus 4.8", 1_000_000),
    listed("claude-subscription", "claude-opus-4-7", "Claude Opus 4.7", 1_000_000),
    listed("claude-subscription", "claude-opus-4-5-20251101", "Claude Opus 4.5", 200_000),
    listed("openai-chatgpt", "gpt-5", "GPT-5 (ChatGPT)", 272_000),
    listed("openai", "gpt-5", "GPT-5", 272_000),
    listed("openai", "gpt-5-codex", "GPT-5 Codex", 272_000),
    listed("zai", "glm-5.3", "GLM 5.3", 1_000_000),
    listed("zai-api", "glm-5.3", "GLM 5.3", 1_000_000),
};

fn listed(provider: []const u8, id: []const u8, name: []const u8, window: u32) Listed {
    return .{ .provider = provider, .id = id, .name = name, .window = window };
}

/// The built-in descriptor with this id.
pub fn find(id: []const u8) ?*const Descriptor {
    for (&BUILT_IN) |*descriptor| {
        if (std.mem.eql(u8, descriptor.id, id)) return descriptor;
    }
    return null;
}

/// The most bytes of a descriptor's JSON form.
pub const JSON_BYTES_MAX: u32 = 16 * 1024;

pub const ParseError = codec.DecodeError || error{ DescriptorTooLarge, InvalidDescriptor };

/// A descriptor from its JSON form (the members of `Descriptor`, `quirks` and `flags` with
/// their defaults). Strings live in the arena. The custom wire needs a plugin, so it is
/// refused here.
pub fn parse_json(
    arena: std.mem.Allocator,
    text: []const u8,
    diagnostic: ?*codec.Diagnostic,
) ParseError!Descriptor {
    if (text.len > JSON_BYTES_MAX) return error.DescriptorTooLarge;
    const descriptor = try codec.decode(Descriptor, arena, text, diagnostic);
    try validate(&descriptor);
    return descriptor;
}

pub fn validate(descriptor: *const Descriptor) error{InvalidDescriptor}!void {
    if (descriptor.id.len == 0 or descriptor.id.len > 64) return error.InvalidDescriptor;
    for (descriptor.id) |c| {
        const ok = std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.';
        if (!ok) return error.InvalidDescriptor;
    }
    const url = descriptor.base_url;
    const scheme_ok = std.mem.startsWith(
        u8,
        url,
        "https://",
    ) or std.mem.startsWith(u8, url, "http://");
    if (!scheme_ok) return error.InvalidDescriptor;
    if (std.mem.endsWith(u8, url, "/")) return error.InvalidDescriptor;
    if (descriptor.wire == .custom) return error.InvalidDescriptor;
}

/// The URL path that the wire appends to the base.
pub fn path_of(wire: Wire) []const u8 {
    return switch (wire) {
        .anthropic => "/messages",
        .responses => "/responses",
        .chat => "/chat/completions",
        .custom => "",
    };
}

const testing = std.testing;

test "providers descriptor: built-ins are valid and unique" {
    for (&BUILT_IN, 0..) |*descriptor, index| {
        try validate(descriptor);
        for (BUILT_IN[index + 1 ..]) |other|
            try testing.expect(!std.mem.eql(u8, descriptor.id, other.id));
    }
    try testing.expectEqual(Wire.anthropic, find("anthropic").?.wire);
    try testing.expect(find("anthropic").?.flags.keepwarm);
    // Keepwarm only where the provider caches with explicit marks.
    for (BUILT_IN) |descriptor|
        if (descriptor.flags.keepwarm) try testing.expectEqual(Wire.anthropic, descriptor.wire);
    const subscription = find("claude-subscription").?;
    try testing.expectEqual(Auth.subscription, subscription.auth);
    try testing.expectEqual(Wire.anthropic, subscription.wire);
    try testing.expect(subscription.quirks.claude_code);
    // Only the subscription speaks as Claude Code.
    try testing.expect(!find("anthropic").?.quirks.claude_code);
    try testing.expect(find("openai-codex") == null);
}

test "providers descriptor: each catalog model names a built-in provider" {
    for (CATALOG) |model| {
        try std.testing.expect(find(model.provider) != null);
        try std.testing.expect(model.id.len > 0);
        try std.testing.expect(model.window > 0);
    }
}

test "providers descriptor: the JSON form" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const parsed = try parse_json(arena,
        \\{"id":"acme","base_url":"https://api.acme.test/v1","auth":"bearer","wire":"chat",
        \\ "quirks":{"images":"none"},"flags":{"effort_levels":false}}
    , null);
    try testing.expectEqualStrings("acme", parsed.id);
    try testing.expectEqual(Images.none, parsed.quirks.images);
    try testing.expect(!parsed.flags.effort_levels);
    try testing.expectError(error.InvalidDescriptor, parse_json(arena,
        \\{"id":"acme","base_url":"ftp://x","auth":"bearer","wire":"chat"}
    , null));
    try testing.expectError(error.InvalidDescriptor, parse_json(arena,
        \\{"id":"acme","base_url":"https://x","auth":"bearer","wire":"custom"}
    , null));
    try testing.expectError(error.UnknownName, parse_json(arena,
        \\{"id":"acme","base_url":"https://x","auth":"bearer","wire":"soap"}
    , null));
}
