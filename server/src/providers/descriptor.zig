//! Provider descriptors: data that names a provider's wire family, endpoint, auth, quirks and
//! capability flags. A new provider on a known wire is one more descriptor, not new code.

const std = @import("std");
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
        .id = "openai-chatgpt",
        .base_url = "https://api.openai.com/v1",
        .auth = .subscription,
        .wire = .responses,
        .key_env = "CHATGPT_ACCESS_TOKEN",
        .quirks = .{ .session_header = true },
        .flags = .{ .thinking_in_history = true, .effort_cache_safe = .yes },
    },
    .{
        .id = "openai",
        .base_url = "https://api.openai.com/v1",
        .auth = .bearer,
        .wire = .chat,
        .key_env = "OPENAI_API_KEY",
        .quirks = .{ .completion_tokens_field = true },
        .flags = .{ .effort_cache_safe = .yes },
    },
    chat(
        "openrouter",
        "https://openrouter.ai/api/v1",
        "OPENROUTER_API_KEY",
        .{ .router_headers = true },
    ),
    chat(
        "google",
        "https://generativelanguage.googleapis.com/v1beta/openai",
        "GEMINI_API_KEY",
        .{},
    ),
    chat("deepseek", "https://api.deepseek.com", "DEEPSEEK_API_KEY", .{ .images = .none }),
    chat("mistral", "https://api.mistral.ai/v1", "MISTRAL_API_KEY", .{}),
    chat("groq", "https://api.groq.com/openai/v1", "GROQ_API_KEY", .{}),
    chat("cerebras", "https://api.cerebras.ai/v1", "CEREBRAS_API_KEY", .{}),
    chat("fireworks", "https://api.fireworks.ai/inference/v1", "FIREWORKS_API_KEY", .{}),
    chat("together", "https://api.together.xyz/v1", "TOGETHER_API_KEY", .{}),
    chat("xai", "https://api.x.ai/v1", "XAI_API_KEY", .{}),
    chat("nvidia", "https://integrate.api.nvidia.com/v1", "NVIDIA_API_KEY", .{}),
    chat("vercel-ai-gateway", "https://ai-gateway.vercel.sh/v1", "AI_GATEWAY_API_KEY", .{}),
    chat("moonshotai", "https://api.moonshot.ai/v1", "MOONSHOT_API_KEY", .{}),
    glm("zai", "https://api.z.ai/api/coding/paas/v4", "ZAI_API_KEY"),
    glm("zai-api", "https://api.z.ai/api/paas/v4", "ZAI_GENERAL_API_KEY"),
};

fn chat(id: []const u8, base_url: []const u8, key_env: []const u8, quirks: Quirks) Descriptor {
    return .{
        .id = id,
        .base_url = base_url,
        .auth = .bearer,
        .wire = .chat,
        .key_env = key_env,
        .quirks = quirks,
        .flags = CHAT_FLAGS,
    };
}

fn glm(id: []const u8, base_url: []const u8, key_env: []const u8) Descriptor {
    return .{
        .id = id,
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
    try testing.expect(find("claude-subscription") == null);
    try testing.expect(find("openai-codex") == null);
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
