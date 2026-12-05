//! Plugin descriptors: what `register` returns, a JSON array of provider, tool, context,
//! command and limit descriptors. Registration only describes; the server checks every
//! descriptor here and the whole batch in registry.zig before it publishes anything.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Framer = @import("../providers/sse.zig");
const mcp_names = @import("../mcp/names.zig");
const service_module = @import("service.zig");

pub const Kind = enum { provider, tool, context, command, limit };
/// The wire of a provider descriptor. `custom` is the direct provider API: the plugin builds
/// the request and reads the frames (custom_wire.zig).
pub const Wire = enum { anthropic, responses, openai, custom };
pub const Framing = Framer.Framing;
pub const ProviderHook = enum { response };
pub const ContextHook = enum { before_request, before_fold, after_fold };
/// A provider's credential strategy instead of `key_env`; the tags are the descriptor's words.
/// `claude-subscription`: the user's Claude login (`CLAUDE_CODE_OAUTH_TOKEN`, else the Claude
/// Code login). Only the provider `claude-subscription` on the Anthropic wire with
/// `override: true` may use it.
pub const CredentialStrategy = enum {
    @"claude-subscription",
    @"chatgpt-oauth",
    @"codex-oauth",
};
pub const CHATGPT_ID = "openai-chatgpt";
pub const CODEX_ID = "openai-codex";
pub const CODEX_BASE = "https://chatgpt.com/backend-api/codex";
/// The one provider id that may use the `claude-subscription` strategy.
pub const CLAUDE_SUBSCRIPTION_ID = "claude-subscription";

/// The most descriptors one registration returns.
pub const DESCRIPTORS_MAX: u32 = 256;
/// The most models of one provider descriptor.
pub const MODELS_MAX: u32 = 256;
/// The most bytes of a registration's JSON.
pub const REGISTER_BYTES_MAX: u32 = 1 << 20;
pub const ID_BYTES_MAX: u32 = 57;
pub const TEXT_BYTES_MAX: u32 = 16 * 1024;

pub const Model = struct {
    id: []const u8,
    name: []const u8,
    window: u32,
};

pub const USAGE_API_VERSION = 1;

pub const Provider = struct {
    id: []const u8,
    wire: Wire,
    base: []const u8,
    /// The one environment variable the host reads the credential from ("" for none). Not
    /// read with a credential strategy.
    key_env: []const u8 = "",
    /// null: the credential comes from `key_env`.
    credential_strategy: ?CredentialStrategy = null,
    /// A fixed HTTPS origin, present only for usage API version 1.
    usage_origin: ?[]const u8 = null,
    models_origin: ?[]const u8 = null,
    models: []const Model = &.{},
    hook: ?ProviderHook = null,
    /// The custom wire's framing; the host owns HTTP and splits the frames.
    framing: Framing = .ndjson,
    description: []const u8 = "",
    /// Replaces the built-in provider of the same id: the one way to win a built-in id.
    override: bool = false,
};

pub const Tool = struct {
    id: []const u8,
    description: []const u8,
    /// JSON Schema object text.
    input_schema: []const u8,
    /// A service tool: the host sends its requests (service.zig). Null: a plain tool.
    service: ?service_module.Service = null,
};

pub const Context = struct {
    id: []const u8,
    hook: ContextHook,
};

pub const Command = struct {
    id: []const u8,
    description: []const u8 = "",
};

pub const Limit = struct {
    id: []const u8,
    description: []const u8 = "",
};

pub const Descriptor = union(Kind) {
    provider: Provider,
    tool: Tool,
    context: Context,
    command: Command,
    limit: Limit,

    pub fn id(descriptor: Descriptor) []const u8 {
        return switch (descriptor) {
            inline else => |payload| payload.id,
        };
    }
};

pub const Parsed = union(enum) {
    descriptors: []const Descriptor,
    refused: []const u8,
};

/// Parses `register`'s output. Strings live in `arena`.
pub fn parse_batch(arena: Allocator, text: []const u8) Allocator.Error!Parsed {
    if (text.len > REGISTER_BYTES_MAX) return refuse(arena, "the registration is over 1 MiB", .{});
    const root = std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        text,
        .{},
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return refuse(arena, "the registration is not JSON", .{}),
    };
    if (root != .array)
        return refuse(arena, "the registration is not a JSON array of descriptors", .{});
    const items = root.array.items;
    if (items.len > DESCRIPTORS_MAX) return refuse(
        arena,
        "the registration has {d} descriptors; at most {d}",
        .{ items.len, DESCRIPTORS_MAX },
    );
    const out = try arena.alloc(Descriptor, items.len);
    for (items, out, 0..) |item, *slot, index| {
        switch (try parse_one(arena, item)) {
            .descriptor => |descriptor| slot.* = descriptor,
            .refused => |why| return refuse(arena, "descriptor {d}: {s}", .{ index + 1, why }),
        }
    }
    assert(out.len == items.len);
    assert(out.len <= DESCRIPTORS_MAX);
    return .{ .descriptors = out };
}

const One = union(enum) {
    descriptor: Descriptor,
    refused: []const u8,
};

fn refuse(arena: Allocator, comptime format: []const u8, args: anytype) Allocator.Error!Parsed {
    return .{ .refused = try arena.print(format, args) };
}

fn one_refused(arena: Allocator, comptime format: []const u8, args: anytype) Allocator.Error!One {
    return .{ .refused = try arena.print(format, args) };
}

fn parse_one(arena: Allocator, item: std.json.Value) Allocator.Error!One {
    if (item != .object) return one_refused(arena, "a descriptor is a JSON object", .{});
    const kind_value = item.object.get("kind") orelse return one_refused(
        arena,
        "the field \"kind\" is missing",
        .{},
    );
    if (kind_value != .string) return one_refused(arena, "kind is not a string", .{});
    const kind = std.meta.stringToEnum(Kind, kind_value.string) orelse
        return one_refused(
            arena,
            "the kind \"{s}\" is not provider, tool, context, command or limit",
            .{kind_value.string},
        );
    return switch (kind) {
        inline else => |tag| fields_of(arena, tag, item.object),
    };
}

/// The fields of each kind; `kind` is read already.
fn FieldsOf(comptime kind: Kind) type {
    return switch (kind) {
        .provider => enum {
            kind,
            id,
            wire,
            base,
            key_env,
            credential_strategy,
            models,
            hook,
            provider_api,
            usage_api,
            models_api,
            usage_origin,
            framing,
            description,
            override,
        },
        .tool => enum { kind, id, description, input_schema, service_version, base, key_env },
        .context => enum { kind, id },
        .command => enum { kind, id, description },
        .limit => enum { kind, id, description },
    };
}

fn fields_of(
    arena: Allocator,
    comptime kind: Kind,
    object: std.json.ObjectMap,
) Allocator.Error!One {
    const Field = FieldsOf(kind);
    var it = object.iterator();
    while (it.next()) |member| {
        if (std.meta.stringToEnum(Field, member.key_ptr.*) == null) {
            return one_refused(
                arena,
                "a {s} descriptor has no field \"{s}\"",
                .{ @tagName(kind), member.key_ptr.* },
            );
        }
    }
    const id = text_field(object, "id") orelse return one_refused(arena, "id is not a string", .{});
    if (kind == .tool) {
        mcp_names.plugin_claim(id) catch return one_refused(
            arena,
            "the tool id \"{s}\" claims the MCP name space (mcp__)",
            .{id},
        );
    }
    if (!valid_id(id)) return one_refused(
        arena,
        "the id \"{s}\" is not 1 to 57 of A-Z a-z 0-9 _ - . without __",
        .{id},
    );
    assert(id.len > 0);
    assert(id.len <= ID_BYTES_MAX);
    switch (kind) {
        .provider => return provider_of(arena, id, object),
        .tool => {
            const description = text_field(
                object,
                "description",
            ) orelse return one_refused(arena, "tool {s}: description is not a string", .{id});
            const schema = text_field(
                object,
                "input_schema",
            ) orelse return one_refused(arena, "tool {s}: input_schema is not a string", .{id});
            const parsed = std.json.parseFromSliceLeaky(
                std.json.Value,
                arena,
                schema,
                .{},
            ) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return one_refused(
                    arena,
                    "tool {s}: input_schema is not JSON object text",
                    .{id},
                ),
            };
            if (parsed != .object)
                return one_refused(arena, "tool {s}: input_schema is not JSON object text", .{id});
            var tool: Tool = .{ .id = id, .description = description, .input_schema = schema };
            const version = object.get("service_version");
            if (version != null or object.get("base") != null or object.get("key_env") != null) {
                if (version == null or version.? != .integer or
                    version.?.integer != service_module.VERSION)
                {
                    return one_refused(arena, "tool {s}: service_version is not 1", .{id});
                }
                const base = text_field(object, "base") orelse "";
                const origin = service_module.origin_of(base) orelse
                    return one_refused(
                        arena,
                        "tool {s}: base is not one HTTP(S) origin (scheme, host, port)",
                        .{id},
                    );
                const key_env = text_field(object, "key_env") orelse "";
                if (!service_module.valid_key_env(key_env)) return one_refused(
                    arena,
                    "tool {s}: key_env is not an environment variable name",
                    .{id},
                );
                tool.service = .{ .base = origin, .key_env = key_env };
            }
            return .{ .descriptor = .{ .tool = tool } };
        },
        .context => {
            const hook = std.meta.stringToEnum(ContextHook, id) orelse
                return one_refused(arena, "context {s}: unknown context hook", .{id});
            return .{ .descriptor = .{ .context = .{ .id = id, .hook = hook } } };
        },
        .command => return .{ .descriptor = .{ .command = .{ .id = id, .description = text_field(
            object,
            "description",
        ) orelse "" } } },
        .limit => return .{ .descriptor = .{ .limit = .{ .id = id, .description = text_field(
            object,
            "description",
        ) orelse "" } } },
    }
}

fn models_origin_of(base: []const u8) ?[]const u8 {
    const authority = std.mem.cutPrefix(u8, base, "https://") orelse return null;
    const end = std.mem.findScalar(u8, authority, '/') orelse authority.len;
    return usage_origin_of(base[0 .. "https://".len + end]);
}

fn provider_of(arena: Allocator, id: []const u8, object: std.json.ObjectMap) Allocator.Error!One {
    const wire_value = object.get("wire") orelse return one_refused(
        arena,
        "provider {s}: wire is missing",
        .{id},
    );
    const wire = enum_field(Wire, wire_value) orelse return one_refused(
        arena,
        "provider {s}: wire is not anthropic, responses, openai or custom",
        .{id},
    );
    var provider: Provider = .{ .id = id, .wire = wire, .base = text_field(
        object,
        "base",
    ) orelse "" };
    if (provider.base.len == 0)
        return one_refused(arena, "provider {s}: base is not a nonempty string", .{id});
    provider.key_env = text_field(object, "key_env") orelse "";
    provider.description = text_field(object, "description") orelse "";
    if (object.get("override")) |v| {
        if (v != .bool) return one_refused(arena, "provider {s}: override is not a boolean", .{id});
        provider.override = v.bool;
    }
    if (object.get("credential_strategy")) |v| {
        const text = if (v == .string) v.string else "";
        const strategy = std.meta.stringToEnum(CredentialStrategy, text) orelse return one_refused(
            arena,
            "provider {s}: unknown provider credential strategy",
            .{id},
        );
        switch (strategy) {
            .@"claude-subscription" => {
                // A custom wire gives no native model, so it cannot be the native Claude route.
                if (wire == .custom) return one_refused(
                    arena,
                    "provider {s}: the custom wire cannot use the claude-subscription strategy",
                    .{id},
                );
                if (wire != .anthropic) return one_refused(
                    arena,
                    "provider {s}: the claude-subscription strategy needs the anthropic wire",
                    .{id},
                );
                if (!std.mem.eql(u8, id, CLAUDE_SUBSCRIPTION_ID)) return one_refused(
                    arena,
                    "provider {s}: only the provider claude-subscription may use the " ++
                        "claude-subscription strategy",
                    .{id},
                );
                if (!provider.override) return one_refused(
                    arena,
                    "provider {s}: the claude-subscription strategy needs \"override\": true",
                    .{id},
                );
            },
            .@"chatgpt-oauth" => {
                if (wire != .responses or !provider.override or
                    !std.mem.eql(u8, id, CHATGPT_ID) or
                    !std.mem.eql(u8, provider.base, "https://api.openai.com/v1"))
                {
                    return one_refused(arena, "provider {s}: invalid ChatGPT login route", .{id});
                }
            },
            .@"codex-oauth" => {
                if (wire != .responses or !provider.override or
                    !std.mem.eql(u8, id, CODEX_ID) or
                    !std.mem.eql(u8, provider.base, CODEX_BASE))
                {
                    return one_refused(arena, "provider {s}: invalid Codex login route", .{id});
                }
            },
        }
        provider.credential_strategy = strategy;
    }
    if (object.get("models_api")) |version| {
        if (version != .integer or version.integer != 1 or wire == .custom)
            return one_refused(arena, "provider {s}: invalid models_api", .{id});
        provider.models_origin = models_origin_of(provider.base) orelse
            return one_refused(arena, "provider {s}: catalog base needs HTTPS", .{id});
    }
    const usage_api = object.get("usage_api");
    if (usage_api != null or object.get("usage_origin") != null) {
        const version = usage_api orelse
            return one_refused(arena, "provider {s}: usage_origin needs usage_api 1", .{id});
        if (version != .integer or version.integer != USAGE_API_VERSION)
            return one_refused(arena, "provider {s}: usage_api is not 1", .{id});
        const origin = text_field(object, "usage_origin") orelse "";
        provider.usage_origin = usage_origin_of(origin) orelse
            return one_refused(arena, "provider {s}: usage needs one HTTPS origin", .{id});
    }
    if (object.get("hook")) |v| {
        provider.hook = enum_field(
            ProviderHook,
            v,
        ) orelse return one_refused(arena, "provider {s}: hook is not \"response\"", .{id});
    }
    if (wire == .custom) {
        const api = object.get("provider_api") orelse return one_refused(
            arena,
            "provider {s}: the custom wire needs provider_api 1",
            .{id},
        );
        if (api != .integer or api.integer != 1)
            return one_refused(arena, "provider {s}: provider_api is not 1", .{id});
        if (object.get("framing")) |v| {
            provider.framing = enum_field(Framing, v) orelse return one_refused(
                arena,
                "provider {s}: framing is not \"ndjson\" or \"sse\"",
                .{id},
            );
        }
    }
    if (object.get("models")) |v| {
        if (v != .array or v.array.items.len > MODELS_MAX) return one_refused(
            arena,
            "provider {s}: models is not an array of at most 256 models",
            .{id},
        );
        const models = try arena.alloc(Model, v.array.items.len);
        for (v.array.items, models) |item, *model| {
            model.* = model_of(item) orelse return one_refused(
                arena,
                "provider {s}: a model is not {{id, name, window}}",
                .{id},
            );
        }
        provider.models = models;
    }
    return .{ .descriptor = .{ .provider = provider } };
}

fn usage_origin_of(text: []const u8) ?[]const u8 {
    const origin = service_module.origin_of(text) orelse return null;
    if (!std.mem.startsWith(u8, origin, "https://")) return null;
    return origin;
}

fn model_of(item: std.json.Value) ?Model {
    if (item != .object) return null;
    const id = text_field(item.object, "id") orelse return null;
    const name = text_field(item.object, "name") orelse return null;
    const window = item.object.get("window") orelse return null;
    if (window != .integer or window.integer <= 0 or window.integer > std.math.maxInt(u32))
        return null;
    if (id.len == 0) return null;
    return .{ .id = id, .name = name, .window = @intCast(window.integer) };
}

fn text_field(object: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = object.get(key) orelse return null;
    if (v != .string or v.string.len > TEXT_BYTES_MAX) return null;
    return v.string;
}

fn enum_field(comptime E: type, v: std.json.Value) ?E {
    if (v != .string) return null;
    return std.meta.stringToEnum(E, v.string);
}

/// 1 to 57 bytes of `A-Z a-z 0-9 _ - .`, no `__` and no `_` at an end: an id is one part of
/// a `plugin__<plugin>__<tool>` name and of a `provider.<id>.request` operation.
pub fn valid_id(id: []const u8) bool {
    if (id.len == 0 or id.len > ID_BYTES_MAX) return false;
    if (id[0] == '_' or id[id.len - 1] == '_') return false;
    if (std.mem.find(u8, id, "__") != null) return false;
    for (id) |byte| switch (byte) {
        'a'...'z', 'A'...'Z', '0'...'9', '_', '-', '.' => {},
        else => return false,
    };
    return true;
}

const testing = std.testing;

fn parse_test(text: []const u8) !Parsed {
    // The tests read the result before the arena goes; the strings they compare are literals.
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const parsed = try parse_batch(arena_state.allocator(), text);
    return switch (parsed) {
        .descriptors => |list| .{ .descriptors = list[0..0] },
        .refused => .{ .refused = "refused" },
    };
}

test "plugin descriptor: every kind registers" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const parsed = try parse_batch(arena_state.allocator(),
        \\[{"kind":"provider","id":"custom-wire","wire":"custom","provider_api":1,"framing":"ndjson","base":"http://127.0.0.1:1/x","models":[{"id":"m","name":"M","window":1000}]},
        \\ {"kind":"tool","id":"echo","description":"Echo","input_schema":"{\"type\":\"object\"}"},
        \\ {"kind":"context","id":"before_request"},
        \\ {"kind":"command","id":"status"},
        \\ {"kind":"limit","id":"spend"}]
    );
    const kinds = [_]Kind{ .provider, .tool, .context, .command, .limit };
    var got: [5]Kind = undefined;
    for (parsed.descriptors, &got) |descriptor, *kind| kind.* = descriptor;
    try testing.expectEqualSlices(Kind, &kinds, &got);
}

test "plugin descriptor: an unknown kind is refused" {
    try testing.expect(try parse_test("[{\"kind\":\"hook\",\"id\":\"a\"}]") == .refused);
}

test "plugin descriptor: an unknown field is refused" {
    try testing.expect(
        try parse_test("[{\"kind\":\"command\",\"id\":\"a\",\"run\":true}]") == .refused,
    );
}

test "plugin descriptor: a tool cannot claim the MCP name space" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const parsed = try parse_batch(
        arena_state.allocator(),
        "[{\"kind\":\"tool\",\"id\":\"mcp__files__read\",\"description\":\"\",\"input_schema\":" ++
            "\"{}\"}]",
    );
    try testing.expect(std.mem.find(u8, parsed.refused, "claims the MCP name space") != null);
}

test "plugin descriptor: a schema that is not object text is refused" {
    try testing.expect(try parse_test(
        "[{\"kind\":\"tool\",\"id\":\"a\",\"description\":\"\",\"input_schema\":\"[]\"}]",
    ) == .refused);
}

test "plugin descriptor: a custom wire needs provider_api 1" {
    try testing.expect(try parse_test(
        "[{\"kind\":\"provider\",\"id\":\"a\",\"wire\":\"custom\",\"base\":\"http://x\"}]",
    ) == .refused);
}

/// The refusal text of a one-descriptor registration; "" when it registers.
fn refusal_test(arena: Allocator, text: []const u8) ![]const u8 {
    return switch (try parse_batch(arena, text)) {
        .descriptors => "",
        .refused => |why| why,
    };
}

const SUBSCRIPTION_HEAD = "[{\"kind\":\"provider\",\"base\":\"https://api.anthropic.com\"," ++
    "\"credential_strategy\":\"claude-subscription\",";

test "plugin descriptor: the claude-subscription strategy registers on claude-subscription, anthropic, override" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const parsed = try parse_batch(
        arena_state.allocator(),
        SUBSCRIPTION_HEAD ++
            "\"id\":\"claude-subscription\",\"wire\":\"anthropic\",\"override\":true}]",
    );
    try testing.expectEqual(
        @as(?CredentialStrategy, .@"claude-subscription"),
        parsed.descriptors[0].provider.credential_strategy,
    );
}

test "plugin descriptor: an unknown credential strategy is refused" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const why = try refusal_test(arena_state.allocator(), "[{\"kind\":\"provider\",\"id\":\"a\"," ++
        "\"wire\":\"anthropic\",\"base\":\"http://x\",\"credential_strategy\":\"oauth\"}]");
    try testing.expect(std.mem.find(u8, why, "unknown provider credential strategy") != null);
}

test "plugin descriptor: claude-subscription on another provider id is refused" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const why = try refusal_test(
        arena_state.allocator(),
        SUBSCRIPTION_HEAD ++ "\"id\":\"claude-native\",\"wire\":\"anthropic\",\"override\":true}]",
    );
    try testing.expect(std.mem.find(u8, why, "only the provider claude-subscription") != null);
}

test "plugin descriptor: claude-subscription on a wire other than anthropic is refused" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const why = try refusal_test(
        arena_state.allocator(),
        SUBSCRIPTION_HEAD ++
            "\"id\":\"claude-subscription\",\"wire\":\"openai\",\"override\":true}]",
    );
    try testing.expect(std.mem.find(u8, why, "needs the anthropic wire") != null);
}

test "plugin descriptor: claude-subscription without override is refused" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const why = try refusal_test(
        arena_state.allocator(),
        SUBSCRIPTION_HEAD ++ "\"id\":\"claude-subscription\",\"wire\":\"anthropic\"}]",
    );
    try testing.expect(std.mem.find(u8, why, "needs \"override\": true") != null);
}

test "plugin descriptor: the custom wire with claude-subscription is refused" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const why = try refusal_test(arena_state.allocator(), SUBSCRIPTION_HEAD ++
        "\"id\":\"claude-subscription\",\"wire\":\"custom\",\"provider_api\":1,\"override\":true" ++
        "}]");
    try testing.expect(
        std.mem.find(
            u8,
            why,
            "the custom wire cannot use the claude-subscription strategy",
        ) != null,
    );
}

test "plugin descriptor: a provider names its credential variable with key_env, not credential_env" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const parsed = try parse_batch(arena, "[{\"kind\":\"provider\",\"id\":\"a\"," ++
        "\"wire\":\"openai\",\"base\":\"http://x\",\"key_env\":\"A_KEY\"}]");
    try testing.expectEqualStrings("A_KEY", parsed.descriptors[0].provider.key_env);
    const why = try refusal_test(arena, "[{\"kind\":\"provider\",\"id\":\"a\"," ++
        "\"wire\":\"openai\",\"base\":\"http://x\",\"credential_env\":\"A_KEY\"}]");
    try testing.expect(std.mem.find(u8, why, "no field \"credential_env\"") != null);
}

test "plugin descriptor: a registration that is not an array is refused" {
    try testing.expect(try parse_test("{}") == .refused);
}
test "plugin descriptor: a service tool registers its origin and credential name" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const parsed = try parse_batch(arena_state.allocator(),
        \\[{"kind":"tool","id":"search","description":"","input_schema":"{}","service_version":1,"base":"https://jira.example/","key_env":"YMIR_JIRA_PAT"}]
    );
    const service = parsed.descriptors[0].tool.service.?;
    try testing.expectEqualStrings("https://jira.example", service.base);
    try testing.expectEqualStrings("YMIR_JIRA_PAT", service.key_env);
}

test "plugin descriptor: a service tool needs version 1, an origin and a variable name" {
    const head = "[{\"kind\":\"tool\",\"id\":\"s\",\"description\":\"\",\"input_schema\":\"{}\",";
    try testing.expect(try parse_test(head ++
        "\"service_version\":2,\"base\":\"https://a.example\",\"key_env\":\"K\"}]") == .refused);
    try testing.expect(
        try parse_test(head ++ "\"base\":\"https://a.example\",\"key_env\":\"K\"}]") == .refused,
    );
    try testing.expect(try parse_test(head ++
        "\"service_version\":1,\"base\":\"https://a.example/rest\",\"key_env\":\"K\"}]") ==
        .refused);
    try testing.expect(try parse_test(
        head ++ "\"service_version\":1,\"base\":\"https://a.example\",\"key_env\":\"not a name\"}]",
    ) == .refused);
    try testing.expect(
        try parse_test(
            head ++ "\"service_version\":1,\"base\":\"https://a.example\"}]",
        ) == .refused,
    );
}

test "plugin descriptor: codex-oauth registers on openai-codex, responses, override" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ok_json = "[{\"kind\":\"provider\",\"id\":\"openai-codex\",\"wire\":\"responses\"," ++
        "\"base\":\"https://chatgpt.com/backend-api/codex\"," ++
        "\"credential_strategy\":\"codex-oauth\",\"override\":true}]";
    const parsed = try parse_batch(arena, ok_json);
    try testing.expectEqualStrings("openai-codex", parsed.descriptors[0].provider.id);
    try testing.expectEqual(
        @as(?CredentialStrategy, .@"codex-oauth"),
        parsed.descriptors[0].provider.credential_strategy,
    );
    const bad_id = "[{\"kind\":\"provider\",\"id\":\"other\",\"wire\":\"responses\"," ++
        "\"base\":\"https://chatgpt.com/backend-api/codex\"," ++
        "\"credential_strategy\":\"codex-oauth\",\"override\":true}]";
    const why = try refusal_test(arena, bad_id);
    try testing.expect(std.mem.find(u8, why, "invalid Codex login route") != null);
    const no_override = "[{\"kind\":\"provider\",\"id\":\"openai-codex\"," ++
        "\"wire\":\"responses\",\"base\":\"https://chatgpt.com/backend-api/codex\"," ++
        "\"credential_strategy\":\"codex-oauth\"}]";
    try testing.expect(try parse_test(no_override) == .refused);
    const wrong_base = "[{\"kind\":\"provider\",\"id\":\"openai-codex\"," ++
        "\"wire\":\"responses\",\"base\":\"https://api.openai.com/v1\"," ++
        "\"credential_strategy\":\"codex-oauth\",\"override\":true}]";
    try testing.expect(try parse_test(wrong_base) == .refused);
}
