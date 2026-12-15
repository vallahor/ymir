//! The model list of a provider's API ("Refresh models" on Settings > Providers): one GET of
//! `<base>/models` with the key, parsed and filtered as the reference does (odin/ymir
//! a0301b53d, src/provider_meta/catalog.odin and endpoints.odin). The client keeps the list,
//! as the reference's Providers page keeps it.

const std = @import("std");
const service = @import("../plugin/service.zig");
const adapter = @import("../providers/adapter.zig");

pub const Listed = struct { id: []const u8, name: []const u8, window: u32 };

/// The most models of one list: a huge catalog cannot grow the picker without bound.
pub const LISTED_MAX = 256;

/// The reference text when a refresh gets no list (src/gui/app_provider_catalogs.odin:28).
pub const UNAVAILABLE = "Model discovery unavailable. Check the account/key and retry " ++
    "Refresh models. Published Z.ai models remain available as a fallback; access depends " ++
    "on your plan.";

/// The providers whose API list the Providers page refreshes
/// (src/gui/app_provider_catalogs.odin:8-10).
const MANAGED = [_][]const u8{ "openai", "openai-chatgpt", "openai-codex", "zai", "zai-api" };

pub fn managed(id: []const u8) bool {
    for (MANAGED) |name| {
        if (std.mem.eql(u8, name, id)) return true;
    }
    return false;
}

const GLM: [1]Listed = .{.{ .id = "glm-5.3", .name = "GLM 5.3", .window = 1_000_000 }};

/// Published model ids, not an entitlement check: a list that the API gives replaces them.
pub fn fallback(provider: []const u8) []const Listed {
    if (std.mem.eql(u8, provider, "zai") or std.mem.eql(u8, provider, "zai-api")) return &GLM;
    return &.{};
}

/// The ChatGPT logins, which have no built-in route but a model list
/// (src/provider_meta/endpoints.odin:20-22 and providers.odin:6-7).
pub const Login = enum {
    chatgpt,
    codex,

    pub fn of(provider: []const u8) ?Login {
        if (std.mem.eql(u8, provider, "openai-chatgpt")) return .chatgpt;
        if (std.mem.eql(u8, provider, "openai-codex")) return .codex;
        return null;
    }

    pub fn key_env(login: Login) []const u8 {
        return switch (login) {
            .chatgpt => "CHATGPT_ACCESS_TOKEN",
            .codex => "YMIR_CODEX_ACCESS_TOKEN",
        };
    }

    /// The Codex list has its own URL (src/provider_meta/catalog.odin:12-13).
    pub fn url(login: Login) []const u8 {
        return switch (login) {
            .chatgpt => "https://api.openai.com/v1/models",
            .codex => "https://chatgpt.com/backend-api/codex/models?client_version=1.0.0",
        };
    }

    /// The headers after Authorization (src/provider_meta/headers.odin:13-18). The list
    /// request has no cache key, so no `session_id`.
    pub fn headers(
        login: Login,
        arena: std.mem.Allocator,
        key: []const u8,
    ) error{OutOfMemory}![]const service.Header {
        switch (login) {
            .chatgpt => return &.{},
            .codex => {
                const out = try arena.alloc(service.Header, 3);
                out[0] = .{ .name = "OpenAI-Beta", .value = "responses=experimental" };
                out[1] = .{ .name = "originator", .value = "ymir" };
                const account = try adapter.account_of(arena, key);
                if (account.len == 0) return out[0..2];
                out[2] = .{ .name = "ChatGPT-Account-Id", .value = account };
                return out;
            },
        }
    }
};

/// `<base>/models`, as the reference's `models_url`.
pub fn models_url(arena: std.mem.Allocator, base: []const u8) error{OutOfMemory}![]const u8 {
    return std.mem.concat(arena, u8, &.{ std.mem.trimEnd(u8, base, "/"), "/models" });
}

/// One GET of `url` with `key` as a bearer token and `headers`. The body of a 2xx answer; null
/// for another answer or none (a null `transport` sends nothing).
pub fn fetch(
    arena: std.mem.Allocator,
    transport: ?service.Transport,
    url: []const u8,
    key: []const u8,
    headers: []const service.Header,
) error{OutOfMemory}!?[]const u8 {
    const http = transport orelse return null;
    const origin = origin: {
        const after_scheme = (std.mem.find(u8, url, "://") orelse return null) + 3;
        const end = std.mem.findAnyPos(u8, url, after_scheme, "/?") orelse url.len;
        break :origin service.origin_of(url[0..end]) orelse return null;
    };
    const response = http.send(arena, .{
        .method = .GET,
        .origin = origin,
        .url = url,
        .headers = headers,
        .body = null,
        .authorization = try std.mem.concat(arena, u8, &.{ "Bearer ", key }),
        .timeout_ms = service.CATALOG_TIMEOUT_MS,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Setup, error.Transport, error.Timeout, error.Limit => return null,
    };
    if (response.status < 200 or response.status > 299) return null;
    return response.body;
}

/// The models of a listing body: OpenAI's `data`, Google's `models` (`models/` names), and for
/// the ChatGPT logins their `models` with `slug`. An OpenAI list keeps chat models only. Each
/// id once, at most `LISTED_MAX`; a body that does not parse gives none.
pub fn parse(
    arena: std.mem.Allocator,
    provider: []const u8,
    body: []const u8,
) error{OutOfMemory}![]const Listed {
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{}) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return &.{},
        };
    var listed = try listing(arena, root);
    const login = std.mem.eql(u8, provider, "openai-codex") or
        std.mem.eql(u8, provider, "openai-chatgpt");
    if (login) {
        if (array_of(root, "models")) |models| listed = try login_listing(arena, models);
    }
    const openai = login or std.mem.eql(u8, provider, "openai");
    var out: std.ArrayList(Listed) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for (listed) |model| {
        if (seen.contains(model.id)) continue;
        if (openai and !openai_chat(model.id)) continue;
        try seen.put(arena, model.id, {});
        try out.append(arena, model);
        if (out.items.len == LISTED_MAX) break;
    }
    return out.items;
}

/// `data` (else `models`): `id` (else `name` less `models/`), `display_name` (else `name`, else
/// the id) and `context_length`.
fn listing(arena: std.mem.Allocator, root: std.json.Value) error{OutOfMemory}![]const Listed {
    const items = array_of(root, "data") orelse array_of(root, "models") orelse return &.{};
    var out: std.ArrayList(Listed) = .empty;
    for (items) |item| {
        var id = string_of(item, "id");
        if (id.len == 0) {
            const name = string_of(item, "name");
            id = if (std.mem.startsWith(u8, name, "models/")) name["models/".len..] else name;
        }
        if (id.len == 0) continue;
        var name = string_of(item, "display_name");
        if (name.len == 0) name = string_of(item, "name");
        if (name.len == 0) name = id;
        const window = window_of(item, "context_length");
        try out.append(arena, .{ .id = id, .name = name, .window = window });
    }
    return out.items;
}

/// The ChatGPT login's `models`: `slug` (else `id`), not `visibility` "hide", `display_name`
/// and `context_window`; at most `LISTED_MAX`.
fn login_listing(
    arena: std.mem.Allocator,
    items: []const std.json.Value,
) error{OutOfMemory}![]const Listed {
    var out: std.ArrayList(Listed) = .empty;
    for (items) |item| {
        var id = string_of(item, "slug");
        if (id.len == 0) id = string_of(item, "id");
        if (id.len == 0) continue;
        if (std.mem.eql(u8, string_of(item, "visibility"), "hide")) continue;
        const name = string_of(item, "display_name");
        try out.append(arena, .{
            .id = id,
            .name = if (name.len > 0) name else id,
            .window = window_of(item, "context_window"),
        });
        if (out.items.len == LISTED_MAX) break;
    }
    return out.items;
}

/// An OpenAI chat model: a chat prefix, and not audio, realtime, speech, image or search.
fn openai_chat(id: []const u8) bool {
    const prefixes = [_][]const u8{ "gpt-", "chatgpt-", "codex-", "o1", "o3", "o4" };
    const chat = for (prefixes) |prefix| {
        if (std.mem.startsWith(u8, id, prefix)) break true;
    } else false;
    if (!chat) return false;
    const other = [_][]const u8{
        "audio", "realtime", "transcribe", "tts", "image", "search", "deep-research",
    };
    for (other) |word| {
        if (std.mem.find(u8, id, word) != null) return false;
    }
    return true;
}

fn array_of(value: std.json.Value, name: []const u8) ?[]const std.json.Value {
    if (value != .object) return null;
    const member = value.object.get(name) orelse return null;
    if (member != .array) return null;
    return member.array.items;
}

fn string_of(value: std.json.Value, name: []const u8) []const u8 {
    if (value != .object) return "";
    const member = value.object.get(name) orelse return "";
    return if (member == .string) member.string else "";
}

fn window_of(value: std.json.Value, name: []const u8) u32 {
    if (value != .object) return 0;
    const member = value.object.get(name) orelse return 0;
    return switch (member) {
        .integer => |number| std.math.cast(u32, number) orelse 0,
        else => 0,
    };
}

pub const OPENAI_ROUTE = "openai";
pub const OPENAI_MODELS_URL = "https://api.openai.com/v1/models";

pub const RefreshMode = enum { due, now };
pub const RefreshOutcome = enum { fresh, refreshed, failed, locked };

/// Persists an `openai` model list into `<dir>/openai.json` under its route lock.
/// When `listed` is empty, preserves any prior entries and records `http_status`.
pub fn save_openai_entries(
    arena: std.mem.Allocator,
    io: std.Io,
    dir: []const u8,
    key: []const u8,
    listed: []const Listed,
    now_ms: i64,
    lock_now_ms: i64,
) error{OutOfMemory}!RefreshOutcome {
    if (dir.len == 0) return .failed;
    model_catalog.make_dir(io, dir) catch return .failed;
    if (!model_catalog.lock(io, dir, OPENAI_ROUTE, lock_now_ms)) return .locked;
    defer model_catalog.unlock(io, dir, OPENAI_ROUTE);
    const key_tag = model_catalog.key_tag_of(key);
    const prior = try model_catalog.read(arena, io, dir, OPENAI_ROUTE);
    const prior_list: ?*const model_catalog.List = if (prior) |*found| &found.list else null;
    if (listed.len > 0) {
        const entries = try arena.alloc(model_catalog.Entry, listed.len);
        for (listed, entries) |model, *entry| entry.* = .{
            .id = model.id,
            .name = model.name,
            .window = model.window,
        };
        const list: model_catalog.List = .{
            .route = OPENAI_ROUTE,
            .source = .openai_models,
            .origin = .live,
            .fetched_ms = now_ms,
            .version = "",
            .key_tag = key_tag,
            .entries = entries,
        };
        write_catalog_logged(io, arena, dir, &list) catch |err| return err;
        return .refreshed;
    }
    var kept: model_catalog.List = if (prior_list) |found| found.* else .{
        .route = OPENAI_ROUTE,
        .source = .openai_models,
        .origin = .cached,
        .fetched_ms = 0,
        .key_tag = key_tag,
        .entries = &.{},
    };
    kept.failure = .http_status;
    kept.failed_ms = now_ms;
    write_catalog_logged(io, arena, dir, &kept) catch |err| return err;
    return .failed;
}

/// Refreshes `<dir>/openai.json` from `https://api.openai.com/v1/models` when due (or now).
pub fn refresh_openai(
    arena: std.mem.Allocator,
    io: std.Io,
    dir: []const u8,
    transport: ?service.Transport,
    key: []const u8,
    now_ms: i64,
    lock_now_ms: i64,
    mode: RefreshMode,
) error{OutOfMemory}!RefreshOutcome {
    if (dir.len == 0 or key.len == 0) return .failed;
    const key_tag = model_catalog.key_tag_of(key);
    const prior = try model_catalog.read(arena, io, dir, OPENAI_ROUTE);
    const prior_list: ?*const model_catalog.List = if (prior) |*found| &found.list else null;
    switch (mode) {
        .now => {},
        .due => {
            const due = model_catalog.refresh_due(
                prior_list,
                now_ms,
                key_tag,
                "",
                model_catalog.REFRESH_INTERVAL_MS,
            );
            if (due == null) return .fresh;
        },
    }
    var listed: []const Listed = &.{};
    if (try fetch(arena, transport, OPENAI_MODELS_URL, key, &.{})) |body| {
        listed = try parse(arena, OPENAI_ROUTE, body);
    }
    return save_openai_entries(arena, io, dir, key, listed, now_ms, lock_now_ms);
}

fn write_catalog_logged(
    io: std.Io,
    scratch: std.mem.Allocator,
    dir: []const u8,
    list: *const model_catalog.List,
) error{OutOfMemory}!void {
    model_catalog.write(io, scratch, dir, list) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NameTooLong, error.WriteFailed => {
            std.log.warn("model catalog: {s} list not written: {t}", .{ list.route, err });
        },
    };
}

const provider_keys = @import("provider_keys.zig");
const model_catalog = @import("../catalog/model_catalog.zig");
const process_module = @import("process.zig");
const Runner = @import("runner.zig");
const testing = std.testing;

test "api catalog: openai and z.ai lists keep chat models, once each, at most 256" {
    // reference: src/provider_meta/catalog_test.odin:8-28
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var listed = try parse(
        arena,
        "openai",
        "{\"data\":[{\"id\":\"gpt-5\"},{\"id\":\"text-embedding-3-large\"}," ++
            "{\"id\":\"gpt-audio\"},{\"id\":\"gpt-5\"},{\"id\":\"o3\"},{\"id\":\"gpt-image-1\"}]}",
    );
    try testing.expectEqual(2, listed.len);
    try testing.expectEqualStrings("gpt-5", listed[0].id);
    for ([_][]const u8{ "openai-chatgpt", "openai-codex" }) |provider| {
        listed = try parse(
            arena,
            provider,
            "{\"models\":[{\"slug\":\"gpt-5-codex\",\"display_name\":\"Codex\"," ++
                "\"context_window\":272000},{\"slug\":\"gpt-hidden\",\"visibility\":\"hide\"}," ++
                "{\"slug\":\"gpt-5-codex\"}]}",
        );
        try testing.expectEqual(1, listed.len);
        try testing.expectEqual(272000, listed[0].window);
        try testing.expectEqualStrings("Codex", listed[0].name);
        try testing.expectEqual(0, (try parse(arena, provider, "invalid")).len);
    }
    listed = try parse(arena, "zai-api",
        \\{"data":[{"id":"glm-5.3","context_length":1000000}]}
    );
    try testing.expectEqual(1, listed.len);
    for ([_][]const u8{ "zai", "zai-api" }) |provider| {
        try testing.expectEqualStrings("glm-5.3", fallback(provider)[0].id);
    }
    try testing.expectEqual(0, fallback("openai-codex").len);
    var body: std.Io.Writer.Allocating = .init(arena);
    try body.writer.writeAll("{\"data\":[");
    for (0..300) |index| {
        if (index > 0) try body.writer.writeByte(',');
        try body.writer.print("{{\"id\":\"gpt-{d}\"}}", .{index});
    }
    try body.writer.writeAll("]}");
    try testing.expectEqual(256, (try parse(arena, "openai", body.written())).len);
}

test "api catalog: a listing gives id, name and window; an error body gives none" {
    // reference: src/provider_meta/contract_test.odin:53-58
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const listed = try parse(
        arena,
        "google",
        "{\"models\":[{\"name\":\"models/gemini-fixture\",\"display_name\":\"Fixture\"," ++
            "\"context_length\":123}]}",
    );
    try testing.expectEqual(1, listed.len);
    try testing.expectEqualStrings("gemini-fixture", listed[0].id);
    try testing.expectEqualStrings("Fixture", listed[0].name);
    try testing.expectEqual(123, listed[0].window);
    for ([_][]const u8{ "", "not json", "{\"error\":{}}" }) |body| {
        try testing.expectEqual(0, (try parse(arena, "openai", body)).len);
    }
    try testing.expectEqualStrings("GLM 5.3", fallback("zai")[0].name);
    try testing.expectEqual(1_000_000, fallback("zai")[0].window);
}

/// Answers each GET with `status` and `body`, and keeps the request.
const FakeListing = struct {
    status: u16,
    body: []const u8,
    url: []const u8 = "",
    authorization: []const u8 = "",
    /// The other headers, each as `name: value\n`.
    headers: []const u8 = "",

    fn transport(fake: *FakeListing) service.Transport {
        return .{ .context = fake, .send_fn = send, .exchange_fn = exchange };
    }

    fn send(
        context: *anyopaque,
        arena: std.mem.Allocator,
        request: service.Send,
    ) service.Transport.Error!service.Response {
        const fake: *FakeListing = @ptrCast(@alignCast(context));
        if (request.method != .GET) return error.Setup;
        fake.url = try arena.dupe(u8, request.url);
        fake.authorization = try arena.dupe(u8, request.authorization);
        var joined: std.ArrayList(u8) = .empty;
        for (request.headers) |header| {
            try joined.print(arena, "{s}: {s}\n", .{ header.name, header.value });
        }
        fake.headers = joined.items;
        return .{ .status = fake.status, .body = fake.body };
    }

    fn exchange(
        _: *anyopaque,
        _: std.mem.Allocator,
        _: service.WebSocket,
    ) service.Transport.WebSocketError![]const []const u8 {
        return error.Transport;
    }
};

test "api catalog: Refresh models asks the provider's /models with its key" {
    // reference: src/gui/app_provider_catalogs.odin:13-47 and src/gui/app_providers.odin:755-760
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try tmp.dir.writeFile(io, .{ .sub_path = "env", .data = "ZAI_API_KEY=zai-fake\n" });
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const path = try std.fs.path.join(arena, &.{ base, "env" });
    var shell: std.process.Environ.Map = .init(gpa);
    defer shell.deinit();
    var keys: provider_keys.Keys = try .init(gpa, io, &shell, path);
    defer keys.deinit();
    var fake: FakeListing = .{
        .status = 200,
        .body = "{\"data\":[{\"id\":\"glm-6\",\"context_length\":2000}]}",
    };
    const sources: Runner.ProviderSources = .{
        .keys = &keys,
        .plugins = null,
        .sign_in = false,
        .transport = fake.transport(),
    };
    const listed = try Runner.provider_models_get(arena, sources, "zai");
    try testing.expectEqualStrings("https://api.z.ai/api/coding/paas/v4/models", fake.url);
    try testing.expectEqualStrings("Bearer zai-fake", fake.authorization);
    try testing.expectEqual(1, listed.models.models.len);
    try testing.expectEqualStrings("zai", listed.models.models[0].provider);
    try testing.expectEqualStrings("glm-6", listed.models.models[0].id);
    try testing.expectEqual(2000, listed.models.models[0].context_window);
    try testing.expectEqualStrings("", listed.models.message);
    fake.status = 401;
    const failed = try Runner.provider_models_get(arena, sources, "zai");
    try testing.expectEqualStrings(UNAVAILABLE, failed.models.message);
    try testing.expectEqualStrings("glm-5.3", failed.models.models[0].id);
    // No key, or a provider with no managed list: refused.
    const no_key = try Runner.provider_models_get(arena, sources, "openai");
    try testing.expectEqualStrings("provider", no_key.refused.path);
    const unmanaged = try Runner.provider_models_get(arena, sources, "groq");
    try testing.expectEqualStrings("provider", unmanaged.refused.path);
}

test "api catalog: the ChatGPT logins list their models with the login headers" {
    // reference: src/provider_meta/catalog.odin:9-18 and src/provider_meta/headers.odin:13-22
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const claims = "{\"https://api.openai.com/auth\":{\"chatgpt_account_id\":\"fixture-account\"}}";
    const encoder = std.base64.url_safe_no_pad.Encoder;
    const payload = try arena.alloc(u8, encoder.calcSize(claims.len));
    const encoded = encoder.encode(payload, claims);
    const token = try std.mem.concat(arena, u8, &.{ "e30.", encoded, ".sig" });
    const env = try std.mem.concat(arena, u8, &.{
        "CHATGPT_ACCESS_TOKEN=chatgpt-fake\nYMIR_CODEX_ACCESS_TOKEN=", token, "\n",
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "env", .data = env });
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const path = try std.fs.path.join(arena, &.{ base, "env" });
    var shell: std.process.Environ.Map = .init(gpa);
    defer shell.deinit();
    var keys: provider_keys.Keys = try .init(gpa, io, &shell, path);
    defer keys.deinit();
    var fake: FakeListing = .{
        .status = 200,
        .body = "{\"models\":[{\"slug\":\"gpt-5-codex\",\"display_name\":\"Codex\"," ++
            "\"context_window\":272000}]}",
    };
    const sources: Runner.ProviderSources = .{
        .keys = &keys,
        .plugins = null,
        .sign_in = false,
        .transport = fake.transport(),
    };
    const direct = try Runner.provider_models_get(arena, sources, "openai-chatgpt");
    try testing.expectEqualStrings("https://api.openai.com/v1/models", fake.url);
    try testing.expectEqualStrings("Bearer chatgpt-fake", fake.authorization);
    try testing.expectEqualStrings("", fake.headers);
    try testing.expectEqualStrings("gpt-5-codex", direct.models.models[0].id);
    try testing.expectEqual(272000, direct.models.models[0].context_window);
    const codex = try Runner.provider_models_get(arena, sources, "openai-codex");
    try testing.expectEqualStrings(
        "https://chatgpt.com/backend-api/codex/models?client_version=1.0.0",
        fake.url,
    );
    const bearer = try std.mem.concat(arena, u8, &.{ "Bearer ", token });
    try testing.expectEqualStrings(bearer, fake.authorization);
    try testing.expectEqualStrings("OpenAI-Beta: responses=experimental\noriginator: ymir\n" ++
        "ChatGPT-Account-Id: fixture-account\n", fake.headers);
    try testing.expectEqualStrings("Codex", codex.models.models[0].name);
    try testing.expectEqualStrings("", codex.models.message);
}

test "api catalog: Refresh models caches openai-codex and model/list shows it" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const token = "codex-refresh-fixture-token";
    const env_body = try std.mem.concat(arena, u8, &.{ "YMIR_CODEX_ACCESS_TOKEN=", token, "\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "env", .data = env_body });
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const env_path = try std.fs.path.join(arena, &.{ base, "env" });
    const catalogs_dir = try std.fs.path.join(arena, &.{ base, model_catalog.CATALOGS_FOLDER });
    var shell: std.process.Environ.Map = .init(gpa);
    defer shell.deinit();
    var keys: provider_keys.Keys = try .init(gpa, io, &shell, env_path);
    defer keys.deinit();
    var fake: FakeListing = .{
        .status = 200,
        .body = "{\"models\":[{\"slug\":\"gpt-6.2-sol\",\"display_name\":\"GPT-6.2-Sol\"," ++
            "\"context_window\":272000}]}",
    };
    const sources: Runner.ProviderSources = .{
        .keys = &keys,
        .plugins = null,
        .sign_in = false,
        .transport = fake.transport(),
        .catalogs_dir = catalogs_dir,
        .io = io,
    };
    const codex = try Runner.provider_models_get(arena, sources, "openai-codex");
    try testing.expectEqual(1, codex.models.models.len);
    const cached = (try model_catalog.read(arena, io, catalogs_dir, "openai-codex")) orelse
        return error.TestExpectedEqual;
    try testing.expectEqual(model_catalog.Source.codex_http, cached.list.source);
    try testing.expectEqual(1, cached.list.entries.len);
    try testing.expectEqualStrings("gpt-6.2-sol", cached.list.entries[0].id);

    const env_arg_dir = try std.mem.concat(arena, u8, &.{ "YMIR_CATALOGS_DIR=", catalogs_dir });
    const env_arg_file = try std.mem.concat(arena, u8, &.{ "YMIR_ENV_FILE=", env_path });
    const env_arg_home = try std.mem.concat(arena, u8, &.{ "HOME=", base });
    var sys_clock: @import("../clock.zig").SystemClock = .{ .io = io };
    const listed = try process_module.project_models(arena, io, .{
        .root = base,
        .state = base,
        .clock = sys_clock.clock(),
        .env = &.{ env_arg_dir, env_arg_file, env_arg_home },
    });
    const found = for (listed) |row| {
        if (std.mem.eql(u8, row.provider, "openai-codex") and
            std.mem.eql(u8, row.id, "gpt-6.2-sol")) break row;
    } else return error.TestExpectedEqual;
    try testing.expectEqualStrings("GPT-6.2-Sol", found.name);
    try testing.expectEqual(@as(i64, 272_000), found.context_window);
}

test "api catalog: openai-codex with no login answers the Codex sign-in text" {
    const CodexLogin = @import("codex_login.zig");
    const plugin = @import("../plugin/root.zig");
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const env_path = try std.fs.path.join(arena, &.{ base, "env" });
    var shell: std.process.Environ.Map = .init(gpa);
    defer shell.deinit();
    var keys: provider_keys.Keys = try .init(gpa, io, &shell, env_path);
    defer keys.deinit();
    var fake_http: FakeListing = .{
        .status = 200,
        .body = "{\"models\":[{\"slug\":\"gpt-6.2-codex\"," ++
            "\"display_name\":\"GPT 6.2 Codex\",\"context_window\":272000}]}",
    };

    // 1. No env token and no Codex login: openai-codex answers Failure.unavailable text;
    //    other providers keep "this provider has no key".
    const no_login_sources: Runner.ProviderSources = .{
        .keys = &keys,
        .plugins = null,
        .sign_in = false,
        .transport = fake_http.transport(),
    };
    const codex_no_login = try Runner.provider_models_get(
        arena,
        no_login_sources,
        "openai-codex",
    );
    try testing.expectEqualStrings("provider", codex_no_login.refused.path);
    try testing.expectEqualStrings(
        CodexLogin.Failure.unavailable.text(),
        codex_no_login.refused.text,
    );
    const chatgpt_no_key = try Runner.provider_models_get(
        arena,
        no_login_sources,
        "openai-chatgpt",
    );
    try testing.expectEqualStrings("this provider has no key", chatgpt_no_key.refused.text);
    const openai_no_key = try Runner.provider_models_get(arena, no_login_sources, "openai");
    try testing.expectEqualStrings("this provider has no key", openai_no_key.refused.text);

    // 2. Fake Codex CLI login without an enabled codex-oauth plugin is not invoked.
    const FakeCodex = struct {
        reply: []const u8,
        reads: u32 = 0,

        fn run(
            context: ?*anyopaque,
            _: std.mem.Allocator,
            _: std.Io,
            _: []const []const u8,
            _: []const u8,
            _: bool,
        ) CodexLogin.RunResult {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.reads += 1;
            return .{ .output = self.reply };
        }
    };
    const signed_out = "{\"id\":2,\"result\":{\"authMethod\":null,\"authToken\":null}}";
    var fake_codex: FakeCodex = .{ .reply = signed_out };
    var codex_login: CodexLogin = .{
        .gpa = gpa,
        .io = io,
        .exe = "codex-fake",
        .app_server_run = .{ .context = &fake_codex, .run_fn = FakeCodex.run },
        .temp_dir = base,
    };
    const gated_sources: Runner.ProviderSources = .{
        .keys = &keys,
        .plugins = null,
        .codex_login = &codex_login,
        .sign_in = false,
        .transport = fake_http.transport(),
    };
    const gated = try Runner.provider_models_get(arena, gated_sources, "openai-codex");
    try testing.expectEqual(@as(u32, 0), fake_codex.reads);
    try testing.expectEqualStrings(CodexLogin.Failure.unavailable.text(), gated.refused.text);

    // 3. With an enabled codex-oauth plugin, signed-out and api-key answers report their texts.
    try tmp.dir.createDirPath(io, "pkg");
    try tmp.dir.writeFile(io, .{
        .sub_path = "pkg/plugin.json",
        .data = "{\"id\":\"codex-pkg\",\"version\":\"0.1.0\",\"contract\":1," ++
            "\"experimental\":true,\"runtime\":\"lua\",\"entry\":\"main.lua\"," ++
            "\"roles\":\"server\"}",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "pkg/main.lua",
        .data =
        \\return function(op)
        \\ if op == 'register' then
        \\  return '[{"kind":"provider","id":"openai-codex","wire":"responses",' ..
        \\   '"base":"https://chatgpt.com/backend-api/codex",' ..
        \\   '"credential_strategy":"codex-oauth","override":true}]'
        \\ end
        \\ return '{}'
        \\end
        ,
    });
    var host: plugin.Host = try .init(gpa, io, .{
        .root = base,
        .plugins_dir = try std.fs.path.join(arena, &.{ base, "plugins" }),
        .store_path = try std.fs.path.join(arena, &.{ base, "plugins.db" }),
        .built_in_providers = &.{},
    });
    defer host.deinit();
    try host.install(arena, try std.fs.path.join(arena, &.{ base, "pkg" }), null);
    try host.set(arena, "codex-pkg", .trust, null);
    try host.set(arena, "codex-pkg", .enable, null);
    try host.reload(arena, null);

    const enabled_sources: Runner.ProviderSources = .{
        .keys = &keys,
        .plugins = &host,
        .codex_login = &codex_login,
        .sign_in = false,
        .transport = fake_http.transport(),
    };
    const out_res = try Runner.provider_models_get(arena, enabled_sources, "openai-codex");
    try testing.expectEqual(@as(u32, 1), fake_codex.reads);
    try testing.expectEqualStrings(CodexLogin.Failure.no_login.text(), out_res.refused.text);

    fake_codex.reply = "{\"id\":2,\"result\":" ++
        "{\"authMethod\":\"apiKey\",\"authToken\":\"sk-secret\"}}";
    const key_res = try Runner.provider_models_get(arena, enabled_sources, "openai-codex");
    try testing.expectEqualStrings(CodexLogin.Failure.api_key.text(), key_res.refused.text);
    try testing.expect(std.mem.find(u8, key_res.refused.text, "sk-secret") == null);

    // 4. Valid Codex CLI login token lists models with the Codex headers.
    const claims = "{\"https://api.openai.com/auth\":{\"chatgpt_account_id\":\"acct-2\"}," ++
        "\"exp\":4102444800}";
    const encoder = std.base64.url_safe_no_pad.Encoder;
    const payload = try arena.alloc(u8, encoder.calcSize(claims.len));
    const encoded = encoder.encode(payload, claims);
    const cli_token = try std.mem.concat(arena, u8, &.{ "e30.", encoded, ".sig" });
    fake_codex.reply = try std.fmt.allocPrint(
        arena,
        "{{\"id\":2,\"result\":{{\"authMethod\":\"chatgpt\",\"authToken\":\"{s}\"}}}}",
        .{cli_token},
    );
    const ok_res = try Runner.provider_models_get(arena, enabled_sources, "openai-codex");
    try testing.expectEqual(@as(usize, 1), ok_res.models.models.len);
    try testing.expectEqualStrings("gpt-6.2-codex", ok_res.models.models[0].id);
    const bearer = try std.mem.concat(arena, u8, &.{ "Bearer ", cli_token });
    try testing.expectEqualStrings(bearer, fake_http.authorization);
    try testing.expectEqualStrings(
        "OpenAI-Beta: responses=experimental\noriginator: ymir\nChatGPT-Account-Id: acct-2\n",
        fake_http.headers,
    );

    // 5. YMIR_CODEX_ACCESS_TOKEN keeps priority over Codex CLI login.
    const reads_before_env = fake_codex.reads;
    try tmp.dir.writeFile(io, .{
        .sub_path = "env",
        .data = "YMIR_CODEX_ACCESS_TOKEN=env-tok\n",
    });
    try keys.reload(arena, &.{CodexLogin.TOKEN_ENV});
    const env_res = try Runner.provider_models_get(arena, enabled_sources, "openai-codex");
    try testing.expectEqual(reads_before_env, fake_codex.reads);
    try testing.expectEqual(@as(usize, 1), env_res.models.models.len);
    try testing.expectEqualStrings("Bearer env-tok", fake_http.authorization);
}

test "api catalog: Refresh models caches openai and project_models replaces seed rows" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const state = try std.fs.path.join(arena, &.{ root, "state" });
    const catalogs_dir = try std.fs.path.join(arena, &.{ state, model_catalog.CATALOGS_FOLDER });
    const env_path = try std.fs.path.join(arena, &.{ state, "env" });
    try tmp.dir.createDirPath(io, "state");
    try tmp.dir.writeFile(io, .{
        .sub_path = "state/env",
        .data = "OPENAI_API_KEY=sk-test-openai\n",
    });

    var shell: std.process.Environ.Map = .init(gpa);
    defer shell.deinit();
    var keys: provider_keys.Keys = try .init(gpa, io, &shell, env_path);
    defer keys.deinit();

    var fake: FakeListing = .{
        .status = 200,
        .body = "{\"data\":[{\"id\":\"gpt-6.3-astra\"},{\"id\":\"gpt-6.2-sol\"}," ++
            "{\"id\":\"text-embedding-3-large\"}]}",
    };
    var fake_clock: @import("../clock.zig").FakeClock = .{ .wall = 5_000 };
    const sources: Runner.ProviderSources = .{
        .keys = &keys,
        .plugins = null,
        .sign_in = false,
        .transport = fake.transport(),
        .catalogs_dir = catalogs_dir,
        .io = io,
        .clock = fake_clock.clock(),
    };
    const res = try Runner.provider_models_get(arena, sources, "openai");
    try testing.expectEqual(@as(usize, 2), res.models.models.len);

    const cached = (try model_catalog.read(arena, io, catalogs_dir, "openai")) orelse
        return error.TestExpectedEqual;
    try testing.expectEqual(model_catalog.Source.openai_models, cached.list.source);
    try testing.expectEqual(@as(usize, 2), cached.list.entries.len);

    const env_env = try std.fmt.allocPrint(arena, "YMIR_ENV_FILE={s}", .{env_path});
    const cat_env = try std.fmt.allocPrint(arena, "YMIR_CATALOGS_DIR={s}", .{catalogs_dir});
    const listed = try process_module.project_models(arena, io, .{
        .root = root,
        .state = state,
        .clock = fake_clock.clock(),
        .env = &.{ env_env, cat_env },
    });
    var saw_gpt63 = false;
    var saw_seed_gpt5 = false;
    for (listed) |row| {
        if (!std.mem.eql(u8, row.provider, "openai")) continue;
        if (std.mem.eql(u8, row.id, "gpt-6.3-astra")) saw_gpt63 = true;
        if (std.mem.eql(u8, row.id, "gpt-5")) saw_seed_gpt5 = true;
    }
    try testing.expect(saw_gpt63);
    try testing.expect(!saw_seed_gpt5);
}
