//! Binds a session's selected provider to the host key store and the account-usage transport.
const AccountUsage = @This();
const std = @import("std");
const Cache = @import("../providers/UsageCache.zig");
const Snapshot = @import("../providers/UsageSnapshot.zig");
const public = @import("../providers/public_usage.zig");
const Host = @import("../plugin/host.zig");
const service = @import("../plugin/service.zig");
const Clock = @import("../clock.zig").Clock;
const Keys = @import("provider_keys.zig").Keys;
const ClaudeLogin = @import("claude_login.zig");

gpa: std.mem.Allocator,
clock: Clock,
root: []const u8,
session: []const u8,
plugins: *Host,
keys: *const Keys,
transport: service.Transport,
claude_login: ?*ClaudeLogin = null,

const vtable: Cache.Reader.VTable = .{ .resolve = resolve, .read = read, .reason = reason };
const AGY: Cache.ProviderId = @fromBackingInt(std.math.maxInt(u32));
const Source = union(enum) { public: public.Provider, plugin: Host.UsageOwner };
const Output = [Snapshot.RESPONSE_BYTES_MAX]u8;

pub fn reader(usage: *AccountUsage) Cache.Reader {
    return .{ .context = usage, .vtable = &vtable };
}

fn resolve(context: *anyopaque, scope: Cache.Scope) ?Cache.Key {
    const usage: *AccountUsage = @ptrCast(@alignCast(context));
    if (!std.mem.eql(u8, scope.project_root, usage.root)) return null;
    if (!std.mem.eql(u8, scope.session, usage.session)) return null;
    if (scope.provider.len > Cache.PROVIDER_BYTES_MAX) return null;
    const credential: Cache.CredentialGeneration = @fromBackingInt(usage.keys.generation);
    if (@import("../backend/products.zig").parse_id(scope.provider) == .antigravity)
        return .{ .credential = credential, .provider = AGY, .plugin = @fromBackingInt(0) };
    var memory: std.heap.ArenaAllocator = .init(usage.gpa);
    defer memory.deinit();
    const credentials: UsageCredentials = .{ .usage = usage, .arena = memory.allocator() };
    switch (usage.plugins.usage_source(scope.provider, credentials.source())) {
        .blocked => return null,
        .plugin => |owner| return .{
            .credential = credential,
            .provider = @fromBackingInt(public.PROVIDER_COUNT + @backingInt(owner.entry)),
            .plugin = @fromBackingInt(owner.generation),
        },
        .builtin => {
            const provider = public.source_of(scope.provider) orelse return null;
            _ = credentials.public_credential(provider) orelse return null;
            return .{
                .credential = credential,
                .provider = @fromBackingInt(@backingInt(provider)),
                .plugin = @fromBackingInt(0),
            };
        },
    }
}

/// Explains why `resolve` returned null for a built-in Claude plan provider.
fn reason(context: *anyopaque, scope: Cache.Scope) Cache.Failure {
    const usage: *AccountUsage = @ptrCast(@alignCast(context));
    if (!std.mem.eql(u8, scope.project_root, usage.root)) return .none;
    if (!std.mem.eql(u8, scope.session, usage.session)) return .none;
    if (scope.provider.len > Cache.PROVIDER_BYTES_MAX) return .none;
    if (@import("../backend/products.zig").parse_id(scope.provider) == .antigravity) return .none;
    var memory: std.heap.ArenaAllocator = .init(usage.gpa);
    defer memory.deinit();
    const credentials: UsageCredentials = .{ .usage = usage, .arena = memory.allocator() };
    if (usage.plugins.usage_source(scope.provider, credentials.source()) != .builtin) return .none;
    const provider = public.source_of(scope.provider) orelse return .none;
    return switch (public.endpoint(provider).credential) {
        .key_env => .none,
        .claude_login => blk: {
            const login = usage.claude_login orelse break :blk .no_login;
            const found = login.read(memory.allocator()) catch break :blk .no_login;
            break :blk switch (found) {
                .token => .none,
                .failure => |failure| if (failure == .expired) .login_expired else .no_login,
            };
        },
    };
}

fn source_of(key: Cache.Key) Source {
    const id = @backingInt(key.provider);
    if (id < public.PROVIDER_COUNT) return .{ .public = @fromBackingInt(id) };
    return .{ .plugin = .{
        .entry = @fromBackingInt(id - public.PROVIDER_COUNT),
        .generation = @intCast(@backingInt(key.plugin)),
    } };
}

fn read(
    context: *anyopaque,
    key: Cache.Key,
    deadline_ns: u64,
    buffer: *Output,
) Cache.ReadError!Cache.ReadResult {
    const usage: *AccountUsage = @ptrCast(@alignCast(context));
    if (@backingInt(key.credential) != usage.keys.generation) return error.Unavailable;
    if (usage.clock.monotonic_ns() >= deadline_ns) return error.TimedOut;
    var memory: std.heap.ArenaAllocator = .init(usage.gpa);
    defer memory.deinit();
    const arena = memory.allocator();
    if (key.provider == AGY) {
        const remaining = deadline_ns -| usage.clock.monotonic_ns();
        const ms = @min(Cache.READ_TIMEOUT_MS, remaining / std.time.ns_per_ms);
        if (ms == 0) return error.TimedOut;
        const quota = try @import("../backend/usage.zig").limits(
            arena,
            usage.keys.io,
            &usage.keys.env,
            @intCast(ms),
        );
        var writer: std.Io.Writer = .fixed(buffer);
        @import("../wire/codec.zig").encode(&writer, .{
            .version = Snapshot.VERSION,
            .windows = &quota.rows,
        }) catch return error.InvalidResponse;
        return .{ .snapshot = @intCast(writer.buffered().len) };
    }
    const source = source_of(key);
    const credentials: UsageCredentials = .{ .usage = usage, .arena = arena };
    const request: Host.UsageRequest = switch (source) {
        .public => |provider| request: {
            const endpoint = public.endpoint(provider);
            break :request .{
                .origin = endpoint.origin,
                .path = endpoint.path,
                .credential = credentials.public_credential(provider) orelse
                    return error.Unavailable,
                .headers = endpoint.headers,
            };
        },
        .plugin => |owner| try usage.plugins.construct_usage(
            arena,
            owner,
            credentials.source(),
        ),
    };
    const authorization = arena.print("Bearer {s}", .{request.credential}) catch
        return error.Unavailable;
    const url = std.mem.concat(arena, u8, &.{ request.origin, request.path }) catch
        return error.Unavailable;
    const remaining_ns = deadline_ns -| usage.clock.monotonic_ns();
    const timeout_ms = @divFloor(remaining_ns, std.time.ns_per_ms);
    if (timeout_ms == 0) return error.TimedOut;
    const response = usage.transport.send(arena, .{
        .method = .GET,
        .origin = request.origin,
        .url = url,
        .headers = request.headers,
        .body = null,
        .authorization = authorization,
        .timeout_ms = @intCast(@min(timeout_ms, Cache.READ_TIMEOUT_MS)),
        .usage_body_bytes_max = Snapshot.RESPONSE_BYTES_MAX,
    }) catch |err| return switch (err) {
        error.Timeout => error.TimedOut,
        error.Limit => error.InvalidResponse,
        error.OutOfMemory, error.Setup, error.Transport => error.Unavailable,
    };
    if (usage.clock.monotonic_ns() >= deadline_ns) return error.TimedOut;
    if (@backingInt(key.credential) != usage.keys.generation) return error.Unavailable;
    if (response.status == 429) return .{ .retry_after_ms = response.retry_after_ms orelse 0 };
    if (response.status != 200) return .{ .refused = response.status };
    if (response.body.len > Snapshot.RESPONSE_BYTES_MAX) return error.InvalidResponse;
    const len = switch (source) {
        .public => |provider| public.map(arena, provider, response.body, buffer) catch
            return error.InvalidResponse,
        .plugin => |owner| try usage.map_plugin(arena, owner, response.body, buffer),
    };
    return .{ .snapshot = len };
}

/// Only the host asks for the Claude token, after checking the plugin's consent.
const UsageCredentials = struct {
    usage: *const AccountUsage,
    arena: std.mem.Allocator,

    fn source(credentials: *const UsageCredentials) Host.UsageCredentials {
        return .{
            .environment = .of_environ(&credentials.usage.keys.env),
            .claude_login = .{ .context = credentials, .get_fn = get },
        };
    }

    /// A Claude plan reads with the same token as a plugin with Claude consent.
    fn public_credential(
        credentials: *const UsageCredentials,
        provider: public.Provider,
    ) ?[]const u8 {
        const secret = switch (public.endpoint(provider).credential) {
            .key_env => |name| credentials.usage.keys.env.get(name),
            .claude_login => get(credentials, ClaudeLogin.TOKEN_ENV),
        } orelse return null;
        service.check_credential(secret) catch return null;
        return secret;
    }

    fn get(context: *const anyopaque, name: []const u8) ?[]const u8 {
        const credentials: *const UsageCredentials = @ptrCast(@alignCast(context));
        const usage = credentials.usage;
        std.debug.assert(std.mem.eql(u8, name, ClaudeLogin.TOKEN_ENV));
        // Only Claude Code's login (user decision 2026-12-03): the token variables hold tokens
        // of model calls, and a setup token lacks the user:profile scope of the plan endpoint.
        const login = usage.claude_login orelse return null;
        // Metadata reads only the current login. It never starts a renewer.
        return switch (login.read(credentials.arena) catch return null) {
            .token => |token| token,
            .failure => null,
        };
    }
};

fn map_plugin(
    usage: *AccountUsage,
    arena: std.mem.Allocator,
    owner: Host.UsageOwner,
    body: []const u8,
    buffer: *Output,
) Cache.ReadError!u32 {
    if (!std.unicode.utf8ValidateSlice(body)) return error.Unavailable;
    // Each body byte can expand to at most six bytes inside the JSON string.
    var input: [6 * Snapshot.RESPONSE_BYTES_MAX + 64]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&input);
    const codec = @import("../wire/codec.zig");
    codec.encode(&writer, .{ .version = Snapshot.VERSION, .status = 200, .body = body }) catch
        return error.Unavailable;
    const result = try usage.plugins.map_usage(arena, owner, writer.buffered());
    if (result.len > buffer.len) return error.Unavailable;
    @memcpy(buffer[0..result.len], result);
    return @intCast(result.len);
}

const testing = std.testing;
const builtin = @import("builtin");
const FakeClock = @import("../clock.zig").FakeClock;

const StubTransport = struct {
    result: service.Transport.Error!service.Response = error.Transport,

    fn transport(self: *StubTransport) service.Transport {
        return .{ .context = self, .send_fn = send, .exchange_fn = exchange };
    }

    fn send(
        context: *anyopaque,
        _: std.mem.Allocator,
        _: service.Send,
    ) service.Transport.Error!service.Response {
        const self: *StubTransport = @ptrCast(@alignCast(context));
        return self.result;
    }

    fn exchange(
        _: *anyopaque,
        _: std.mem.Allocator,
        _: service.WebSocket,
    ) service.Transport.WebSocketError![]const []const u8 {
        return error.Transport;
    }
};

fn write_fake_agy(io: std.Io, tmp: *testing.TmpDir, script: []const u8) !void {
    try tmp.dir.createDirPath(io, ".local/bin");
    try tmp.dir.writeFile(io, .{
        .sub_path = ".local/bin/agy",
        .data = script,
        .flags = .{ .permissions = .fromMode(0o755) },
    });
}

test "account usage: antigravity propagates distinct CLI failures and succeeds with env" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var memory: std.heap.ArenaAllocator = .init(gpa);
    defer memory.deinit();
    const arena = memory.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);

    var host: Host = try .init(gpa, io, .{
        .root = root,
        .plugins_dir = try std.fs.path.join(arena, &.{ root, "plugins" }),
        .store_path = try std.fs.path.join(arena, &.{ root, "plugins.db" }),
    });
    defer host.deinit();

    var shell: std.process.Environ.Map = .init(gpa);
    defer shell.deinit();
    try shell.put("HOME", root);
    try shell.put("PATH", "/usr/bin:/bin");
    try shell.put("USER", "tester");
    try shell.put("TMPDIR", "/tmp/agy-test");
    try shell.put("SSL_CERT_FILE", "/tmp/ca-bundle.pem");

    const env_path = try std.fs.path.join(arena, &.{ root, "env" });
    var keys: Keys = try .init(gpa, io, &shell, env_path);
    defer keys.deinit();

    var clock: FakeClock = .{ .wall = 1_797_200_000_000 };
    var stub: StubTransport = .{};
    var usage: AccountUsage = .{
        .gpa = gpa,
        .clock = clock.clock(),
        .root = root,
        .session = "s_agy",
        .plugins = &host,
        .keys = &keys,
        .transport = stub.transport(),
    };
    const scope: Cache.Scope = .{
        .project_root = root,
        .session = "s_agy",
        .provider = "antigravity",
    };

    // Missing executable -> .executable_not_found (not .no_answer).
    {
        var cache: Cache = .empty;
        const view = cache.pull(usage.reader(), scope, clock.clock(), arena);
        try testing.expectEqual(Cache.State.unavailable, view.state);
        try testing.expectEqual(Cache.Failure.executable_not_found, view.failure);
    }

    // Not signed in -> .no_login.
    try write_fake_agy(
        io,
        &tmp,
        "#!/bin/sh\necho 'Error: Please sign in first' >&2\nexit 1\n",
    );
    {
        var cache: Cache = .empty;
        const view = cache.pull(usage.reader(), scope, clock.clock(), arena);
        try testing.expectEqual(Cache.State.unavailable, view.state);
        try testing.expectEqual(Cache.Failure.no_login, view.failure);
    }

    // Non-zero CLI failure -> .cli_failed.
    try write_fake_agy(io, &tmp, "#!/bin/sh\necho 'socket failure' >&2\nexit 1\n");
    {
        var cache: Cache = .empty;
        const view = cache.pull(usage.reader(), scope, clock.clock(), arena);
        try testing.expectEqual(Cache.State.unavailable, view.state);
        try testing.expectEqual(Cache.Failure.cli_failed, view.failure);
    }

    // Malformed CLI JSON -> .invalid_response.
    try write_fake_agy(io, &tmp, "#!/bin/sh\necho '{\"unexpected\":true}'\n");
    {
        var cache: Cache = .empty;
        const view = cache.pull(usage.reader(), scope, clock.clock(), arena);
        try testing.expectEqual(Cache.State.unavailable, view.state);
        try testing.expectEqual(Cache.Failure.invalid_response, view.failure);
    }

    // Valid response with forwarded USER, TMPDIR, SSL_CERT_FILE -> .fresh.
    try write_fake_agy(
        io,
        &tmp,
        "#!/bin/sh\n" ++
            "test \"$USER\" = \"tester\" || exit 2\n" ++
            "test \"$TMPDIR\" = \"/tmp/agy-test\" || exit 3\n" ++
            "test \"$SSL_CERT_FILE\" = \"/tmp/ca-bundle.pem\" || exit 4\n" ++
            "printf '%s\\n' '{\"status\":\"SUCCESS\",\"command\":{\"data\":{\"groups\":[" ++
            "{\"name\":\"Gemini Models\",\"buckets\":[" ++
            "{\"window\":\"weekly\",\"remaining_fraction\":0.80," ++
            "\"reset_time\":\"2026-12-19T22:12:42Z\"}," ++
            "{\"window\":\"5h\",\"remaining_fraction\":0.90," ++
            "\"reset_time\":\"2026-12-14T02:38:01Z\"}]}]}}}'\n",
    );
    {
        var cache: Cache = .empty;
        const view = cache.pull(usage.reader(), scope, clock.clock(), arena);
        try testing.expectEqual(Cache.State.fresh, view.state);
        try testing.expectEqual(Cache.Failure.none, view.failure);
        try testing.expectEqual(@as(u8, 2), view.snapshot.?.row_count);
    }
}

test "account usage: public provider transport timeout and invalid JSON map distinctly" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var memory: std.heap.ArenaAllocator = .init(gpa);
    defer memory.deinit();
    const arena = memory.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);

    var host: Host = try .init(gpa, io, .{
        .root = root,
        .plugins_dir = try std.fs.path.join(arena, &.{ root, "plugins" }),
        .store_path = try std.fs.path.join(arena, &.{ root, "plugins.db" }),
    });
    defer host.deinit();

    var shell: std.process.Environ.Map = .init(gpa);
    defer shell.deinit();
    try shell.put("OPENROUTER_API_KEY", "test-key");

    const env_path = try std.fs.path.join(arena, &.{ root, "env" });
    var keys: Keys = try .init(gpa, io, &shell, env_path);
    defer keys.deinit();

    var clock: FakeClock = .{ .wall = 1_797_200_000_000 };
    var stub: StubTransport = .{ .result = error.Timeout };
    var usage: AccountUsage = .{
        .gpa = gpa,
        .clock = clock.clock(),
        .root = root,
        .session = "s_pub",
        .plugins = &host,
        .keys = &keys,
        .transport = stub.transport(),
    };
    const scope: Cache.Scope = .{
        .project_root = root,
        .session = "s_pub",
        .provider = "openrouter",
    };

    {
        var cache: Cache = .empty;
        const view = cache.pull(usage.reader(), scope, clock.clock(), arena);
        try testing.expectEqual(Cache.State.unavailable, view.state);
        try testing.expectEqual(Cache.Failure.timed_out, view.failure);
    }

    stub.result = .{ .status = 200, .body = "not json" };
    {
        var cache: Cache = .empty;
        const view = cache.pull(usage.reader(), scope, clock.clock(), arena);
        try testing.expectEqual(Cache.State.unavailable, view.state);
        try testing.expectEqual(Cache.Failure.invalid_response, view.failure);
    }
}
