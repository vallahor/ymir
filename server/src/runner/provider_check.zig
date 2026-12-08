//! The check of a provider key before ymir's env file keeps it: one GET with the key, and a
//! 2xx answer means that the key works.

const std = @import("std");
const builtin = @import("builtin");
const service = @import("../plugin/service.zig");
const claude_login = @import("claude_login.zig");
const protocol = @import("../wire/protocol.zig");
const provider_keys = @import("provider_keys.zig");

pub const Transport = service.Transport;

/// How the key goes in the check request.
pub const Header = enum { bearer, x_api_key, goog };

pub const Verify = struct {
    /// A built-in provider id.
    id: []const u8,
    /// GET this with the key.
    url: []const u8,
    header: Header = .bearer,
};

/// The check URL of each built-in provider that has one. The URLs and headers are the
/// reference's provider table (odin/ymir a0301b53d, src/provider_meta/providers.odin:33-50):
/// Settings > Providers shows the same outcome for the same key. Z.ai has none: its key is
/// saved unchecked.
pub const VERIFY = [_]Verify{
    .{ .id = "anthropic", .url = "https://api.anthropic.com/v1/models", .header = .x_api_key },
    .{ .id = "openai", .url = "https://api.openai.com/v1/models" },
    .{ .id = "openrouter", .url = "https://openrouter.ai/api/v1/key" },
    .{
        .id = "google",
        .url = "https://generativelanguage.googleapis.com/v1beta/models",
        .header = .goog,
    },
    .{ .id = "deepseek", .url = "https://api.deepseek.com/models" },
    .{ .id = "mistral", .url = "https://api.mistral.ai/v1/models" },
    .{ .id = "groq", .url = "https://api.groq.com/openai/v1/models" },
    .{ .id = "cerebras", .url = "https://api.cerebras.ai/v1/models" },
    .{ .id = "fireworks", .url = "https://api.fireworks.ai/inference/v1/models" },
    .{ .id = "together", .url = "https://api.together.xyz/v1/models" },
    .{ .id = "xai", .url = "https://api.x.ai/v1/models" },
    .{ .id = "nvidia", .url = "https://integrate.api.nvidia.com/v1/models" },
    .{ .id = "vercel-ai-gateway", .url = "https://ai-gateway.vercel.sh/v1/models" },
    .{ .id = "moonshotai", .url = "https://api.moonshot.ai/v1/models" },
};

/// The outcome texts of a key change; the reference texts (src/i18n/i18n.odin:2005-2013).
pub const CHECKED = "Checked and saved";
pub const UNCHECKED = "Saved (this provider has nothing ymir can check it with)";
pub const REMOVED = "Key removed";
pub const REFUSED = @import("chatgpt_signin.zig").REFUSED;

/// The reference check runs curl with `max-time = 20`.
const TIMEOUT_MS: u32 = 20_000;

/// The HTTP status of the answer as three digits; "000" when no answer came, as curl's
/// `%{http_code}` gives it.
pub const Code = [3]u8;

const NO_ANSWER: Code = "000".*;

pub fn verify_of(id: []const u8) ?Verify {
    for (VERIFY) |verify| {
        if (std.mem.eql(u8, verify.id, id)) return verify;
    }
    return null;
}

/// A 2xx code: the key works.
pub fn passed(code: Code) bool {
    return code[0] == '2';
}

/// One GET of `url` with `key` in `header`; null `transport`: no request can go out, so no
/// answer.
pub fn check(
    arena: std.mem.Allocator,
    transport: ?service.Transport,
    url: []const u8,
    key: []const u8,
    header: Header,
) error{OutOfMemory}!Code {
    const http = transport orelse return NO_ANSWER;
    const origin = origin: {
        const after_scheme = (std.mem.find(u8, url, "://") orelse return NO_ANSWER) + 3;
        const end = std.mem.findScalarPos(u8, url, after_scheme, '/') orelse url.len;
        break :origin service.origin_of(url[0..end]) orelse return NO_ANSWER;
    };
    var headers: [2]service.Header = undefined;
    var count: usize = 0;
    var authorization: []const u8 = "";
    switch (header) {
        .bearer => if (key.len > 0) {
            authorization = try std.mem.concat(arena, u8, &.{ "Bearer ", key });
        },
        .x_api_key => {
            headers[0] = .{ .name = "x-api-key", .value = key };
            headers[1] = .{ .name = "anthropic-version", .value = "2023-06-01" };
            count = 2;
        },
        .goog => {
            headers[0] = .{ .name = "x-goog-api-key", .value = key };
            count = 1;
        },
    }
    const response = http.send(arena, .{
        .method = .GET,
        .origin = origin,
        .url = url,
        .headers = headers[0..count],
        .body = null,
        .authorization = authorization,
        .timeout_ms = TIMEOUT_MS,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Setup, error.Transport, error.Timeout, error.Limit => return NO_ANSWER,
    };
    if (response.status > 999) return NO_ANSWER;
    var code: Code = undefined;
    _ = std.mem.print(&code, "{d:0>3}", .{response.status}) catch unreachable;
    return code;
}

/// The environment of a custom provider: `YMIR_PROVIDER_<NAME>_URL`, `_KEY` and `_MODELS` (a
/// comma list). NAME is the provider id in capitals; a byte that is not a letter or a digit
/// is `_`.
pub const CUSTOM_PREFIX = "YMIR_PROVIDER_";

pub fn custom_var(
    arena: std.mem.Allocator,
    provider: []const u8,
    part: []const u8,
) error{OutOfMemory}![]const u8 {
    const name = try arena.alloc(u8, CUSTOM_PREFIX.len + provider.len + 1 + part.len);
    @memcpy(name[0..CUSTOM_PREFIX.len], CUSTOM_PREFIX);
    for (provider, name[CUSTOM_PREFIX.len..][0..provider.len]) |c, *out| out.* = switch (c) {
        'a'...'z' => std.ascii.toUpper(c),
        'A'...'Z', '0'...'9' => c,
        else => '_',
    };
    name[CUSTOM_PREFIX.len + provider.len] = '_';
    @memcpy(name[CUSTOM_PREFIX.len + provider.len + 1 ..], part);
    return name;
}

/// The custom providers of ymir's env file (`YMIR_PROVIDER_<NAME>_URL`), by name: the name in
/// small letters and its base URL. A variable that the shell sets is not listed: the page
/// cannot remove it.
pub fn custom_of(
    arena: std.mem.Allocator,
    keys: *const provider_keys.Keys,
) error{OutOfMemory}![]const protocol.XCustomProvider {
    var list: std.ArrayList(protocol.XCustomProvider) = .empty;
    var iterator = keys.env.iterator();
    while (iterator.next()) |entry| {
        const name = entry.key_ptr.*;
        if (!std.mem.startsWith(u8, name, CUSTOM_PREFIX)) continue;
        if (!std.mem.endsWith(u8, name, "_URL")) continue;
        if (name.len <= CUSTOM_PREFIX.len + "_URL".len) continue;
        if (keys.source(name) == .none) continue;
        try list.append(arena, .{
            .name = try std.ascii.allocLowerString(
                arena,
                name[CUSTOM_PREFIX.len .. name.len - "_URL".len],
            ),
            .url = entry.value_ptr.*,
        });
    }
    std.mem.sort(protocol.XCustomProvider, list.items, {}, struct {
        fn less(_: void, a: protocol.XCustomProvider, b: protocol.XCustomProvider) bool {
            return std.mem.order(u8, a.name, b.name) == .lt;
        }
    }.less);
    return list.items;
}

/// A key, base URL or model list fits on one line of the env file: no control byte, quote or
/// backslash.
pub fn secret_ok(text: []const u8) bool {
    for (text) |c| {
        if (c < ' ' or c == '"' or c == '\\' or c == 0x7f) return false;
    }
    return true;
}

/// Claude Code's own token: the status run goes without it, so that a token of ymir's does not
/// make Claude Code say "logged in" (src/gui/app_providers.odin:299-300).
const CLAUDE_TOKEN_ENV = "CLAUDE_CODE_OAUTH_TOKEN";
pub const CLAUDE_STATUS_TIMEOUT_MS: u32 = 5_000;
const CLAUDE_OUTPUT_BYTES_MAX = 64 * 1024;

/// The status runs that a test build refused.
var test_refused_runs: std.atomic.Value(u32) = .init(0);

/// Claude Code's login from `claude auth status --json`: logged in, how (`authMethod`), the
/// account email and the plan (`subscriptionType`). An answer that does not parse is no login.
pub fn claude_auth_parse(
    arena: std.mem.Allocator,
    text: []const u8,
) error{OutOfMemory}!protocol.XClaudeLogin {
    const Status = struct {
        loggedIn: ?bool = null,
        authMethod: ?[]const u8 = null,
        email: ?[]const u8 = null,
        subscriptionType: ?[]const u8 = null,
    };
    const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    const status = std.json.parseFromSliceLeaky(Status, arena, text, options) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return .{ .known = true },
        };
    return .{
        .known = true,
        .logged_in = status.loggedIn orelse false,
        .method = status.authMethod orelse "",
        .email = status.email orelse "",
        .plan = status.subscriptionType orelse "",
    };
}

/// Runs `claude auth status --json` with the environment `env` less Claude Code's token. No
/// `claude` on PATH, a failed run or a test build: known, no login.
pub fn claude_status(
    arena: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
) error{OutOfMemory}!protocol.XClaudeLogin {
    return claude_status_with_timeout(arena, io, env, CLAUDE_STATUS_TIMEOUT_MS);
}

pub fn claude_status_with_timeout(
    arena: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    timeout_ms: u32,
) error{OutOfMemory}!protocol.XClaudeLogin {
    if (timeout_ms == 0) return .{ .known = true };
    const exe = try claude_login.which(arena, io, env.get("PATH") orelse "", "claude");
    if (exe.len == 0) return .{ .known = true };
    if (builtin.is_test) {
        _ = test_refused_runs.fetchAdd(1, .monotonic);
        return .{ .known = true };
    }
    var child_env = try env.clone(arena);
    _ = child_env.swapRemove(CLAUDE_TOKEN_ENV);
    const timeout: std.Io.Timeout = .{ .duration = .{
        .raw = .fromMilliseconds(timeout_ms),
        .clock = .awake,
    } };
    const result = std.process.run(arena, io, .{
        .argv = &.{ exe, "auth", "status", "--json" },
        .environ_map = &child_env,
        .stdout_limit = .limited(CLAUDE_OUTPUT_BYTES_MAX),
        .stderr_limit = .limited(CLAUDE_OUTPUT_BYTES_MAX),
        .timeout = timeout.toDeadline(io),
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .known = true },
    };
    return claude_auth_parse(arena, result.stdout);
}

const testing = std.testing;
const Runner = @import("runner.zig");

/// Records the one request of a check and gives back `status`.
const FakeCheck = struct {
    status: u16,
    sends: u32 = 0,
    url: []const u8 = "",
    authorization: []const u8 = "",
    headers: []const service.Header = &.{},

    fn transport(fake: *FakeCheck) service.Transport {
        return .{ .context = fake, .send_fn = send, .exchange_fn = exchange };
    }

    fn send(
        context: *anyopaque,
        arena: std.mem.Allocator,
        request: service.Send,
    ) service.Transport.Error!service.Response {
        const fake: *FakeCheck = @ptrCast(@alignCast(context));
        fake.sends += 1;
        if (request.method != .GET or request.body != null) return error.Setup;
        fake.url = try arena.dupe(u8, request.url);
        fake.authorization = try arena.dupe(u8, request.authorization);
        fake.headers = try arena.dupe(service.Header, request.headers);
        return .{ .status = fake.status, .body = "" };
    }

    fn exchange(
        _: *anyopaque,
        _: std.mem.Allocator,
        _: service.WebSocket,
    ) service.Transport.WebSocketError![]const []const u8 {
        return error.Transport;
    }
};

fn header_value(headers: []const service.Header, name: []const u8) ?[]const u8 {
    for (headers) |header| {
        if (std.mem.eql(u8, header.name, name)) return header.value;
    }
    return null;
}

test "provider check: one GET with the provider's header; a 2xx code is a working key" {
    // reference: src/agent/providers_test.odin:200
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fake: FakeCheck = .{ .status = 200 };
    const anthropic = verify_of("anthropic").?;
    try testing.expectEqualStrings("https://api.anthropic.com/v1/models", anthropic.url);
    const code = try check(arena, fake.transport(), anthropic.url, "k1", anthropic.header);
    try testing.expectEqualStrings("https://api.anthropic.com/v1/models", fake.url);
    try testing.expectEqualStrings("k1", header_value(fake.headers, "x-api-key").?);
    try testing.expectEqualStrings("2023-06-01", header_value(fake.headers, "anthropic-version").?);
    try testing.expectEqualStrings("", fake.authorization);
    try testing.expect(passed(code));
    try testing.expectEqualStrings("200", &code);
    fake.status = 401;
    const refused = try check(arena, fake.transport(), "https://u.test/models", "k", .bearer);
    try testing.expectEqualStrings("Bearer k", fake.authorization);
    try testing.expect(!passed(refused));
    try testing.expectEqualStrings("401", &refused);
    // No answer: curl's write-out code.
    const none = try check(arena, null, "https://u.test/models", "k", .bearer);
    try testing.expectEqualStrings("000", &none);
    // Z.ai has no check URL: its key is saved unchecked.
    try testing.expect(verify_of("zai") == null);
}

test "provider check: a key is saved only after the provider takes it" {
    // reference: src/gui/app_providers.odin:451-460, 821-830 and src/i18n/i18n.odin:2005, 2011-2013
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const path = try std.fs.path.join(arena, &.{ base, "env" });
    var shell: std.process.Environ.Map = .init(gpa);
    defer shell.deinit();
    var keys: provider_keys.Keys = try .init(gpa, io, &shell, path);
    defer keys.deinit();
    var fake: FakeCheck = .{ .status = 401 };
    const sources: Runner.ProviderSources = .{
        .keys = &keys,
        .plugins = null,
        .sign_in = false,
        .transport = fake.transport(),
    };
    const refused = try Runner.provider_key_set(arena, sources, "openai", "sk-fake");
    try testing.expectEqualStrings("key", refused.refused.path);
    try testing.expectEqualStrings("The provider refused it (401)", refused.refused.text);
    try testing.expectEqual(provider_keys.Source.none, keys.source("OPENAI_API_KEY"));
    fake.status = 200;
    const saved = try Runner.provider_key_set(arena, sources, "openai", "sk-fake");
    try testing.expectEqualStrings("Checked and saved", saved.list.message);
    try testing.expectEqualStrings("https://api.openai.com/v1/models", fake.url);
    try testing.expectEqual(provider_keys.Source.file, keys.source("OPENAI_API_KEY"));
    try testing.expect(saved.list.providers[1].verify);
    const sends = fake.sends;
    const unchecked = try Runner.provider_key_set(arena, sources, "zai", "zai-fake");
    try testing.expectEqualStrings(
        "Saved (this provider has nothing ymir can check it with)",
        unchecked.list.message,
    );
    try testing.expectEqual(sends, fake.sends);
    const removed = try Runner.provider_key_set(arena, sources, "openai", null);
    try testing.expectEqualStrings("Key removed", removed.list.message);
    try testing.expectEqual(provider_keys.Source.none, keys.source("OPENAI_API_KEY"));
}

test "provider check: custom names map to variables; a secret is one line with no quote" {
    // reference: src/agent/providers_test.odin:204, 210-215
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings(
        "YMIR_PROVIDER_MY_OLLAMA_URL",
        try custom_var(arena, "my-ollama", "URL"),
    );
    try testing.expect(!secret_ok("a\"b") and !secret_ok("a\nb") and secret_ok("sk-ant-api03-xyz"));
    try tmp.dir.writeFile(io, .{
        .sub_path = "env",
        .data = "YMIR_PROVIDER_OLLAMA_URL=x\nOTHER=y\n",
    });
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const path = try std.fs.path.join(arena, &.{ base, "env" });
    var shell: std.process.Environ.Map = .init(gpa);
    defer shell.deinit();
    var keys: provider_keys.Keys = try .init(gpa, io, &shell, path);
    defer keys.deinit();
    const names = try custom_of(arena, &keys);
    try testing.expectEqual(1, names.len);
    try testing.expectEqualStrings("ollama", names[0].name);
    try testing.expectEqualStrings("x", names[0].url);
}

test "provider check: a custom provider is saved after its /models answers, and removed" {
    // reference: src/gui/app_providers.odin:470-479, 836-862, 868-872
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const path = try std.fs.path.join(arena, &.{ base, "env" });
    var shell: std.process.Environ.Map = .init(gpa);
    defer shell.deinit();
    var keys: provider_keys.Keys = try .init(gpa, io, &shell, path);
    defer keys.deinit();
    var fake: FakeCheck = .{ .status = 401 };
    const sources: Runner.ProviderSources = .{
        .keys = &keys,
        .plugins = null,
        .sign_in = false,
        .transport = fake.transport(),
    };
    const ollama: Runner.CustomChange = .{
        .name = " ollama ",
        .url = " http://127.0.0.1:11434/v1/ ",
        .key = "sk-fake",
        .models = "qwen2.5-coder:7b, llama3.1",
    };
    const refused = try Runner.provider_custom_set(arena, sources, ollama);
    try testing.expectEqualStrings("The provider refused it (401)", refused.refused.text);
    try testing.expectEqualStrings("http://127.0.0.1:11434/v1/models", fake.url);
    try testing.expectEqualStrings("Bearer sk-fake", fake.authorization);
    try testing.expectEqual(provider_keys.Source.none, keys.source("YMIR_PROVIDER_OLLAMA_URL"));
    fake.status = 200;
    const saved = try Runner.provider_custom_set(arena, sources, ollama);
    try testing.expectEqualStrings("Checked and saved", saved.list.message);
    try testing.expectEqual(1, saved.list.custom.len);
    try testing.expectEqualStrings("ollama", saved.list.custom[0].name);
    try testing.expectEqualStrings("http://127.0.0.1:11434/v1", saved.list.custom[0].url);
    var read_buffer: [512]u8 = undefined;
    const written = try tmp.dir.readFile(io, "env", &read_buffer);
    try testing.expectEqualStrings(@import("env_file.zig").HEADER ++
        "YMIR_PROVIDER_OLLAMA_KEY=sk-fake\n" ++
        "YMIR_PROVIDER_OLLAMA_MODELS=qwen2.5-coder:7b, llama3.1\n" ++
        "YMIR_PROVIDER_OLLAMA_URL=http://127.0.0.1:11434/v1\n", written);
    // A quote cannot go in the env file: refused before any request.
    const sends = fake.sends;
    var quoted = ollama;
    quoted.key = "sk\"fake";
    const bad = try Runner.provider_custom_set(arena, sources, quoted);
    try testing.expectEqualStrings("The provider refused it (?)", bad.refused.text);
    try testing.expectEqual(sends, fake.sends);
    // A local server takes no key: no Authorization header, and the key leaves the file.
    var local = ollama;
    local.key = "";
    _ = try Runner.provider_custom_set(arena, sources, local);
    try testing.expectEqualStrings("", fake.authorization);
    try testing.expectEqual(provider_keys.Source.none, keys.source("YMIR_PROVIDER_OLLAMA_KEY"));
    const removed = try Runner.provider_custom_set(arena, sources, .{
        .name = "ollama",
        .remove = true,
    });
    try testing.expectEqualStrings("Key removed", removed.list.message);
    try testing.expectEqual(0, removed.list.custom.len);
    try testing.expectEqual(provider_keys.Source.none, keys.source("YMIR_PROVIDER_OLLAMA_URL"));
}

test "provider check: claude auth status gives the login, its method, email and plan" {
    // reference: src/agent/providers_test.odin:216-217
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const login = try claude_auth_parse(
        arena,
        \\{"loggedIn":true,"authMethod":"claude.ai","email":"a@b","subscriptionType":"max"}
        ,
    );
    try testing.expect(login.known and login.logged_in);
    try testing.expectEqualStrings("claude.ai", login.method);
    try testing.expectEqualStrings("a@b", login.email);
    try testing.expectEqualStrings("max", login.plan);
    // An answer that is not JSON is no login.
    const none = try claude_auth_parse(arena, "Not logged in");
    try testing.expect(none.known and !none.logged_in);
}

test "provider check: a test build never starts claude for its login status" {
    // no reference test: the reference's headless run reads YMIR_CLAUDE_AUTH instead
    // (src/gui/app_providers.odin:290-295); git grep -n 'auth status' a0301b53d -- '*_test.odin'
    // finds none.
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try tmp.dir.writeFile(io, .{ .sub_path = "claude", .data = "#!/bin/sh\nexit 0\n" });
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try env.put("PATH", base);
    const runs = test_refused_runs.load(.monotonic);
    const login = try claude_status(arena, io, &env);
    try testing.expect(login.known and !login.logged_in);
    try testing.expectEqual(runs + 1, test_refused_runs.load(.monotonic));
    // No claude on PATH: known, no login, nothing to run.
    try env.put("PATH", "");
    const missing = try claude_status(arena, io, &env);
    try testing.expect(missing.known and !missing.logged_in);
    try testing.expectEqual(runs + 1, test_refused_runs.load(.monotonic));
}

// no reference test: git grep -n 'custom_names' a0301b53d -- 'src/*_test.odin' finds none.
test "provider check: custom_of includes shell-configured custom providers" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const path = try std.fs.path.join(arena, &.{ base, "env" });
    var shell: std.process.Environ.Map = .init(gpa);
    defer shell.deinit();
    try shell.put("YMIR_PROVIDER_FAKE_URL", "http://127.0.0.1:9/v1");
    var keys: provider_keys.Keys = try .init(gpa, io, &shell, path);
    defer keys.deinit();
    const names = try custom_of(arena, &keys);
    try testing.expectEqual(1, names.len);
    try testing.expectEqualStrings("fake", names[0].name);
    try testing.expectEqualStrings("http://127.0.0.1:9/v1", names[0].url);
}
