//! The ChatGPT login (provider `openai-chatgpt`): the tokens in ymir's env file, shared with
//! the reference, and their renewal at OpenAI's token endpoint. A renewal holds
//! `<env>.refresh-openai-chatgpt.lock` for its whole run and `<env>.lock` only while it reads
//! or writes the file, so a key save never waits for the token request. A newer usable token
//! in the file is taken with no request; a token that one renewal replaced is never renewed
//! twice (`<env>.oauth-openai-chatgpt-last` holds its SHA-256).

const ChatgptLogin = @This();

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const env_file = @import("env_file.zig");
const FileLock = @import("../platform/file_lock.zig");
const transport = @import("../providers/transport.zig");
const Login = @import("../agent/login.zig");
const exchange = @import("../providers/exchange.zig");
const adapter = @import("../providers/adapter.zig");

const Allocator = std.mem.Allocator;

pub const PROVIDER = "openai-chatgpt";
pub const AUTHORIZE_URL = "https://auth.openai.com/oauth/authorize";
pub const TOKEN_URL = "https://auth.openai.com/oauth/token";
pub const RESOURCE = "https://api.openai.com/v1";
pub const SCOPE = "openid profile email offline_access resource.invoke " ++
    "chatgpt.tokens.use.direct";
/// The first sign-in registers ymir; the callback gives its client id.
pub const DYNAMIC_CLIENT = "dynamic_agent_client";
pub const PORT: u16 = 1455;
pub const ACCESS_ENV = "CHATGPT_ACCESS_TOKEN";
pub const REFRESH_ENV = "CHATGPT_REFRESH_TOKEN";
pub const CLIENT_ENV = "CHATGPT_CLIENT_ID";
/// Unix seconds.
pub const EXPIRES_ENV = "CHATGPT_EXPIRES_AT";

/// A token that ends this soon is renewed before the request.
pub const EARLY_S: i64 = 120;
/// The lifetime of a token whose answer names none.
pub const LIFETIME_DEFAULT_S: i64 = 3600;
pub const REFRESH_LOCK_TIMEOUT_MS: u32 = 50_000;
pub const POST_TIMEOUT_MS: u32 = 20_000;
pub const ANSWER_BYTES_MAX: u32 = 64 << 10;

gpa: Allocator,
io: std.Io,
/// ymir's env file.
env_path: []const u8,
token_url: []const u8 = TOKEN_URL,
/// Guards `token`: the agent's task thread and the runner's thread use the login.
mutex: std.Io.Mutex = .init,
/// The newest token that this process took from the file or renewed; once set, the file's
/// tokens win over the shell's.
token: [adapter.CREDENTIAL_BYTES_MAX]u8 = undefined,
token_len: u32 = 0,

pub fn init(gpa: Allocator, io: std.Io, env_path: []const u8) ChatgptLogin {
    return .{ .gpa = gpa, .io = io, .env_path = env_path };
}

/// The login of the agent's requests.
pub fn login(chatgpt: *ChatgptLogin) Login {
    return .{ .context = chatgpt, .prepare_fn = prepare, .renew_fn = renew };
}

/// Forgets the token of this process: a sign-in or a sign-out changed the file.
pub fn forget(chatgpt: *ChatgptLogin) void {
    chatgpt.mutex.lockUncancelable(chatgpt.io);
    defer chatgpt.mutex.unlock(chatgpt.io);
    chatgpt.token_len = 0;
}

fn prepare(
    context: *anyopaque,
    link: transport.Link,
    current: adapter.Credential,
    buffer: []u8,
    note: Login.Note,
) Login.Prepared {
    const chatgpt: *ChatgptLogin = @ptrCast(@alignCast(context));
    const io = chatgpt.io;
    const kept = chatgpt.token_now(current, buffer);
    const exp = token_exp(kept.secret);
    if (exp == 0 or exp > now_s(io) + EARLY_S) return .{ .credential = kept };
    var arena: std.heap.ArenaAllocator = .init(chatgpt.gpa);
    defer arena.deinit();
    var poster: LinkPoster = .{ .link = link };
    const result = refresh(arena.allocator(), io, .{
        .env_path = chatgpt.env_path,
        .rejected = kept.secret,
        .token_url = chatgpt.token_url,
        .poster = poster.poster(),
    });
    switch (result) {
        .adopted, .refreshed => |fresh| if (chatgpt.keep(fresh)) {
            if (copy(buffer, fresh)) |credential| {
                return .{ .credential = credential, .renewed = result == .refreshed };
            }
        },
        .failed => |failure| note_failure(note, failure),
    }
    // A failed renewal before the request: the request's refusal gets no second one.
    return .{ .credential = kept, .renewed = true };
}

fn renew(
    context: *anyopaque,
    link: transport.Link,
    rejected: adapter.Credential,
    buffer: []u8,
    note: Login.Note,
) ?adapter.Credential {
    const chatgpt: *ChatgptLogin = @ptrCast(@alignCast(context));
    var arena: std.heap.ArenaAllocator = .init(chatgpt.gpa);
    defer arena.deinit();
    var poster: LinkPoster = .{ .link = link };
    switch (refresh(arena.allocator(), chatgpt.io, .{
        .env_path = chatgpt.env_path,
        .rejected = rejected.secret,
        .token_url = chatgpt.token_url,
        .poster = poster.poster(),
    })) {
        .adopted, .refreshed => |fresh| {
            if (!chatgpt.keep(fresh)) return null;
            return copy(buffer, fresh);
        },
        .failed => |failure| {
            note_failure(note, failure);
            return null;
        },
    }
}

/// The token to send: this process's newest one, else the selection's (copied to `buffer`).
pub fn token_now(
    chatgpt: *ChatgptLogin,
    selected: adapter.Credential,
    buffer: []u8,
) adapter.Credential {
    chatgpt.mutex.lockUncancelable(chatgpt.io);
    defer chatgpt.mutex.unlock(chatgpt.io);
    if (chatgpt.token_len == 0) return selected;
    return copy(buffer, chatgpt.token[0..chatgpt.token_len]) orelse selected;
}

/// Keeps `fresh` as the token of this process; false when it does not fit.
fn keep(chatgpt: *ChatgptLogin, fresh: []const u8) bool {
    if (fresh.len == 0 or fresh.len > chatgpt.token.len) return false;
    chatgpt.mutex.lockUncancelable(chatgpt.io);
    defer chatgpt.mutex.unlock(chatgpt.io);
    @memcpy(chatgpt.token[0..fresh.len], fresh);
    chatgpt.token_len = @intCast(fresh.len);
    return true;
}

fn copy(buffer: []u8, secret: []const u8) ?adapter.Credential {
    if (secret.len > buffer.len) return null;
    @memcpy(buffer[0..secret.len], secret);
    return .{ .secret = buffer[0..secret.len] };
}

/// The reference notifies the user of a renewal's lock failure; the other failures stay quiet.
fn note_failure(note: Login.Note, failure: Failure) void {
    note.send(.@"error", failure.text() orelse return);
}

pub fn now_s(io: std.Io) i64 {
    const nanoseconds = std.Io.Timestamp.now(io, .real).nanoseconds;
    return @intCast(@divFloor(nanoseconds, std.time.ns_per_s));
}

/// The `exp` of a JWT: only a hint of when to renew, not a check of the token. 0: an opaque
/// or malformed token (the renewal after a refusal still serves it).
pub fn token_exp(token: []const u8) i64 {
    var parts = std.mem.splitScalar(u8, token, '.');
    _ = parts.next() orelse return 0;
    const payload = parts.next() orelse return 0;
    _ = parts.next() orelse return 0;
    if (parts.next() != null) return 0;
    const decoder = std.base64.url_safe_no_pad.Decoder;
    const trimmed = std.mem.trimEnd(u8, payload, "=");
    var bytes: [adapter.CREDENTIAL_BYTES_MAX]u8 = undefined;
    const size = decoder.calcSizeForSlice(trimmed) catch return 0;
    if (size > bytes.len) return 0;
    decoder.decode(bytes[0..size], trimmed) catch return 0;
    var memory: [adapter.CREDENTIAL_BYTES_MAX * 4]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&memory);
    const value = std.json.parseFromSliceLeaky(
        std.json.Value,
        fixed.allocator(),
        bytes[0..size],
        .{},
    ) catch return 0;
    if (value != .object) return 0;
    const exp = value.object.get("exp") orelse return 0;
    const seconds: i64 = switch (exp) {
        .integer => |integer| integer,
        .float => |float| if (float > 0 and float < 1e15) @intFromFloat(float) else 0,
        else => 0,
    };
    return if (seconds > 0) seconds else 0;
}

/// RFC 3986: the unreserved bytes stay, the others are `%XX`.
pub fn url_encode(w: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    for (text) |byte| switch (byte) {
        'A'...'Z', 'a'...'z', '0'...'9', '-', '.', '_', '~' => try w.writeByte(byte),
        else => try w.print("%{X:0>2}", .{byte}),
    };
}

/// The form body of a refresh.
pub fn refresh_body(
    scratch: Allocator,
    client: []const u8,
    refresh_token: []const u8,
) error{OutOfMemory}![]const u8 {
    var out: std.Io.Writer.Allocating = .init(scratch);
    const w = &out.writer;
    form(w, &.{
        .{ "grant_type", "refresh_token" },
        .{ "client_id", client },
        .{ "refresh_token", refresh_token },
    }) catch return error.OutOfMemory;
    return out.written();
}

/// `name=value` pairs joined with `&`, each value URL-encoded.
pub fn form(w: *std.Io.Writer, pairs: []const [2][]const u8) std.Io.Writer.Error!void {
    for (pairs, 0..) |pair, index| {
        if (index > 0) try w.writeByte('&');
        try w.print("{s}=", .{pair[0]});
        try url_encode(w, pair[1]);
    }
}

/// The token endpoint's answer.
pub const Tokens = struct {
    access: []const u8 = "",
    refresh: []const u8 = "",
    expires_in: i64 = 0,
    /// Not empty: an error answer (`error: error_description`), or "not JSON".
    failure: []const u8 = "",
};

pub fn tokens_parse(scratch: Allocator, text: []const u8) error{OutOfMemory}!Tokens {
    const value = std.json.parseFromSliceLeaky(std.json.Value, scratch, text, .{}) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return .{ .failure = "not JSON" },
        };
    if (value != .object) return .{};
    const object = value.object;
    const failure = string_of(object, "error");
    if (failure.len > 0) {
        const description = string_of(object, "error_description");
        if (description.len == 0) return .{ .failure = failure };
        return .{ .failure = try scratch.print("{s}: {s}", .{ failure, description }) };
    }
    const expires: i64 = if (object.get("expires_in")) |v| switch (v) {
        .integer => |integer| integer,
        else => 0,
    } else 0;
    return .{
        .access = string_of(object, "access_token"),
        .refresh = string_of(object, "refresh_token"),
        .expires_in = expires,
    };
}

fn string_of(object: std.json.ObjectMap, name: []const u8) []const u8 {
    const value = object.get(name) orelse return "";
    return if (value == .string) value.string else "";
}

/// The SHA-256 of `token` in lowercase hex.
pub fn fingerprint(token: []const u8) [64]u8 {
    var sum: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(token, &sum, .{});
    return std.fmt.bytesToHex(sum, .lower);
}

/// Sends the form body of a token request; the answer's body, or null with no answer.
pub const Poster = struct {
    context: *anyopaque,
    post_fn: *const fn (
        context: *anyopaque,
        scratch: Allocator,
        url: []const u8,
        body: []const u8,
    ) error{OutOfMemory}!?[]const u8,

    fn post(
        poster: Poster,
        scratch: Allocator,
        url: []const u8,
        body: []const u8,
    ) error{OutOfMemory}!?[]const u8 {
        return poster.post_fn(poster.context, scratch, url, body);
    }
};

/// The poster over the call's HTTP client.
pub const LinkPoster = struct {
    link: transport.Link,

    pub fn poster(link_poster: *LinkPoster) Poster {
        return .{ .context = link_poster, .post_fn = post };
    }

    fn post(
        context: *anyopaque,
        scratch: Allocator,
        url: []const u8,
        body: []const u8,
    ) error{OutOfMemory}!?[]const u8 {
        const link_poster: *LinkPoster = @ptrCast(@alignCast(context));
        const answer = try exchange.send(link_poster.link, scratch, .{
            .method = .POST,
            .url = url,
            .content_type = "application/x-www-form-urlencoded",
            .body = body,
            .bytes_max = ANSWER_BYTES_MAX,
            .timeout_ms = POST_TIMEOUT_MS,
        });
        return switch (answer) {
            .reply => |reply| reply.body,
            .failure => null,
        };
    }
};

/// Why a renewal gave no token; `none`: nothing to tell the user.
pub const Failure = enum {
    none,
    refresh_lock_timeout,
    refresh_lock_unavailable,
    env_lock_timeout,
    env_lock_unavailable,

    pub fn text(failure: Failure) ?[]const u8 {
        return switch (failure) {
            .none => null,
            .refresh_lock_timeout => "OAuth refresh: another ymir process is holding the token " ++
                "lock (timed out after 50 s)",
            .refresh_lock_unavailable => "OAuth refresh: could not open the token lock",
            .env_lock_timeout => "OAuth refresh: env lock timed out after 5 s",
            .env_lock_unavailable => "OAuth refresh: could not open the env lock",
        };
    }

    fn of_env_lock(err: error{ OutOfMemory, LockTimeout, LockUnavailable }) Failure {
        return switch (err) {
            error.OutOfMemory => .none,
            error.LockTimeout => .env_lock_timeout,
            error.LockUnavailable => .env_lock_unavailable,
        };
    }
};

/// A renewal: the file's newer token, a new token, or why there is none. The tokens live in
/// the renewal's scratch.
pub const Refresh = union(enum) {
    adopted: []const u8,
    refreshed: []const u8,
    failed: Failure,
};

pub const RefreshInput = struct {
    env_path: []const u8,
    /// The token that the provider refused or that ends soon.
    rejected: []const u8,
    token_url: []const u8,
    poster: Poster,
};

/// Renews the login whose token `rejected` is (see the file comment).
pub fn refresh(scratch: Allocator, io: std.Io, input: RefreshInput) Refresh {
    return refresh_or_oom(scratch, io, input) catch .{ .failed = .none };
}

fn refresh_or_oom(scratch: Allocator, io: std.Io, input: RefreshInput) error{OutOfMemory}!Refresh {
    const path = input.env_path;
    const rejected = input.rejected;
    if (rejected.len == 0 or path.len == 0) return .{ .failed = .none };
    const refresh_lock_path = try scratch.print("{s}.refresh-{s}.lock", .{ path, PROVIDER });
    var refresh_lock = FileLock.acquire(io, refresh_lock_path, REFRESH_LOCK_TIMEOUT_MS) catch |err|
        return .{ .failed = switch (err) {
            error.Timeout => .refresh_lock_timeout,
            error.Unavailable => .refresh_lock_unavailable,
        } };
    defer refresh_lock.release(io);
    const fresh = fresh: {
        var held = env_file.lock(scratch, io, path) catch |err|
            return .{ .failed = .of_env_lock(err) };
        defer held.release(io);
        break :fresh try env_file.load(scratch, io, path);
    };
    const access = fresh.get(ACCESS_ENV) orelse "";
    const exp = token_exp(access);
    const usable = exp == 0 or exp > now_s(io) + EARLY_S;
    if (!std.mem.eql(u8, access, rejected) and usable and exp >= token_exp(rejected)) {
        if (access.len == 0) return .{ .failed = .none };
        return .{ .adopted = access };
    }
    const mark_path = try scratch.print("{s}.oauth-{s}-last", .{ path, PROVIDER });
    const mark = fingerprint(rejected);
    var mark_buffer: [mark.len + 1]u8 = undefined;
    const cwd = std.Io.Dir.cwd();
    if (cwd.readFile(io, mark_path, &mark_buffer)) |written| {
        if (std.mem.eql(u8, written, &mark)) return .{ .failed = .none };
    } else |_| {}
    const refresh_token = fresh.get(REFRESH_ENV) orelse return .{ .failed = .none };
    const client = fresh.get(CLIENT_ENV) orelse "";
    if (client.len == 0) return .{ .failed = .none };
    const body = try refresh_body(scratch, client, refresh_token);
    const answer = (try input.poster.post(scratch, input.token_url, body)) orelse
        return .{ .failed = .none };
    const tokens = try tokens_parse(scratch, answer);
    if (tokens.failure.len > 0 or tokens.access.len == 0) return .{ .failed = .none };
    // A crash after the request and before the save loses the new token: the user signs in
    // again.
    var held = env_file.lock(scratch, io, path) catch |err|
        return .{ .failed = .of_env_lock(err) };
    defer held.release(io);
    // A sign-out or another account while the request ran must stay.
    const latest = try env_file.load(scratch, io, path);
    if (!std.mem.eql(u8, latest.get(ACCESS_ENV) orelse "", access)) return .{ .failed = .none };
    if (!std.mem.eql(u8, latest.get(REFRESH_ENV) orelse "", refresh_token))
        return .{ .failed = .none };
    const lifetime = if (tokens.expires_in > 0) tokens.expires_in else LIFETIME_DEFAULT_S;
    const expires = try scratch.print("{d}", .{now_s(io) + lifetime});
    _ = env_file.write_locked(scratch, io, path, &.{
        .{ .name = ACCESS_ENV, .value = tokens.access },
        .{ .name = REFRESH_ENV, .value = if (tokens.refresh.len > 0) tokens.refresh else null },
        .{ .name = EXPIRES_ENV, .value = expires },
    }) catch return .{ .failed = .none };
    // Only a renewal that ended is remembered: a failed request may be tried again.
    cwd.writeFile(io, .{
        .sub_path = mark_path,
        .data = &mark,
        .flags = .{ .permissions = if (builtin.os.tag == .windows)
            .default_file
        else
            .fromMode(0o600) },
    }) catch {};
    return .{ .refreshed = tokens.access };
}

const testing = std.testing;
const fake = @import("../providers/fake.zig");

fn jwt(scratch: Allocator, exp: i64) ![]const u8 {
    const payload = try scratch.print("{{\"exp\":{d}}}", .{exp});
    const encoder = std.base64.url_safe_no_pad.Encoder;
    const encoded = try scratch.alloc(u8, encoder.calcSize(payload.len));
    _ = encoder.encode(encoded, payload);
    return scratch.print("e30.{s}.sig", .{encoded});
}

fn env_of(arena: Allocator, tmp: *testing.TmpDir, text: []const u8) ![]const u8 {
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "env", .data = text });
    const base = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    return std.fs.path.join(arena, &.{ base, "env" });
}

const NEW_TOKENS = "{\"access_token\":\"new-access\",\"refresh_token\":\"new-refresh\"," ++
    "\"expires_in\":3600}";

/// A token endpoint in memory: it checks the locks that a request must and must not hold.
const Endpoint = struct {
    env_path: []const u8,
    answer: []const u8 = NEW_TOKENS,
    posts: u32 = 0,
    body: [256]u8 = undefined,
    body_len: u32 = 0,
    /// The refresh lock was held and the env lock free during the request.
    locks_right: bool = true,
    /// A change of the file while the request runs (a sign-in of another account).
    during: ?env_file.Change = null,
    delay_ms: u32 = 0,
    mutex: std.Io.Mutex = .init,

    fn poster(endpoint: *Endpoint) Poster {
        return .{ .context = endpoint, .post_fn = post };
    }

    fn post(
        context: *anyopaque,
        scratch: Allocator,
        _: []const u8,
        body: []const u8,
    ) error{OutOfMemory}!?[]const u8 {
        const endpoint: *Endpoint = @ptrCast(@alignCast(context));
        const io = testing.io;
        const refresh_path = try scratch.print("{s}.refresh-{s}.lock", .{
            endpoint.env_path,
            PROVIDER,
        });
        if (FileLock.acquire(io, refresh_path, 20)) |taken| {
            var lock = taken;
            lock.release(io);
            endpoint.locks_right = false;
        } else |_| {}
        // Blocks (and fails after 5 s) if the request held the env lock.
        const change = endpoint.during orelse env_file.Change{ .name = "YMIR_TEST", .value = "s" };
        _ = env_file.write(scratch, io, endpoint.env_path, &.{change}) catch {
            endpoint.locks_right = false;
        };
        endpoint.mutex.lockUncancelable(io);
        endpoint.posts += 1;
        const size = @min(body.len, endpoint.body.len);
        @memcpy(endpoint.body[0..size], body[0..size]);
        endpoint.body_len = @intCast(size);
        endpoint.mutex.unlock(io);
        if (endpoint.delay_ms > 0) io.sleep(.fromMilliseconds(endpoint.delay_ms), .awake) catch {};
        if (endpoint.answer.len == 0) return null;
        return endpoint.answer;
    }
};

test "chatgpt login: the JWT exp is read; an opaque or malformed token has none" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqual(1_900_000_000, token_exp(try jwt(arena, 1_900_000_000)));
    try testing.expectEqual(0, token_exp("opaque-token"));
    try testing.expectEqual(0, token_exp("a.b"));
    try testing.expectEqual(0, token_exp("a.b.c.d"));
    try testing.expectEqual(0, token_exp("e30.!!!.sig"));
    try testing.expectEqual(0, token_exp("e30.e30.sig"));
    try testing.expectEqual(0, token_exp(try jwt(arena, -5)));
}

test "chatgpt login: the refresh body is a form with encoded values" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    try testing.expectEqualStrings(
        "grant_type=refresh_token&client_id=app_1&refresh_token=a%2Fb%2Bc%3D%20~._-",
        try refresh_body(arena_state.allocator(), "app_1", "a/b+c= ~._-"),
    );
}

test "chatgpt login: the token answer gives tokens, an error text or not JSON" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ok = try tokens_parse(arena, NEW_TOKENS);
    try testing.expectEqualStrings("new-access", ok.access);
    try testing.expectEqualStrings("new-refresh", ok.refresh);
    try testing.expectEqual(3600, ok.expires_in);
    try testing.expectEqualStrings("", ok.failure);
    const described = try tokens_parse(arena, "{\"error\":\"invalid_grant\"," ++
        "\"error_description\":\"used\"}");
    try testing.expectEqualStrings("invalid_grant: used", described.failure);
    const bare = try tokens_parse(arena, "{\"error\":\"invalid_grant\"}");
    try testing.expectEqualStrings("invalid_grant", bare.failure);
    try testing.expectEqualStrings("not JSON", (try tokens_parse(arena, "<html>")).failure);
}

test "chatgpt login: a refresh posts without the env lock, saves the tokens, never twice" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try env_of(arena, &tmp, "CHATGPT_ACCESS_TOKEN=old-access\n" ++
        "CHATGPT_REFRESH_TOKEN=old-refresh\nCHATGPT_CLIENT_ID=fake-client\n");
    var endpoint: Endpoint = .{ .env_path = path };
    const input: RefreshInput = .{
        .env_path = path,
        .rejected = "old-access",
        .token_url = "http://127.0.0.1:1/token",
        .poster = endpoint.poster(),
    };
    const result = refresh(arena, io, input);
    try testing.expectEqualStrings("new-access", result.refreshed);
    try testing.expect(endpoint.locks_right);
    try testing.expectEqualStrings(
        "grant_type=refresh_token&client_id=fake-client&refresh_token=old-refresh",
        endpoint.body[0..endpoint.body_len],
    );
    const values = try env_file.load(arena, io, path);
    try testing.expectEqualStrings("new-access", values.get(ACCESS_ENV).?);
    try testing.expectEqualStrings("new-refresh", values.get(REFRESH_ENV).?);
    try testing.expectEqualStrings("fake-client", values.get(CLIENT_ENV).?);
    try testing.expectEqualStrings("s", values.get("YMIR_TEST").?);
    const expires = try std.fmt.parseInt(i64, values.get(EXPIRES_ENV).?, 10);
    try testing.expect(expires >= now_s(io) + 3500 and expires <= now_s(io) + 3600);
    var mark_buffer: [80]u8 = undefined;
    const mark = try tmp.dir.readFile(io, "env.oauth-openai-chatgpt-last", &mark_buffer);
    try testing.expectEqualStrings(&fingerprint("old-access"), mark);
    // The same refused token again: the file's new token is taken, with no request.
    try testing.expectEqualStrings("new-access", refresh(arena, io, input).adopted);
    try testing.expectEqual(1, endpoint.posts);
    // The renewed token refused, while the mark names it: no request.
    _ = try env_file.write(arena, io, path, &.{.{ .name = ACCESS_ENV, .value = "old-access" }});
    try testing.expect(refresh(arena, io, input).failed == .none);
    try testing.expectEqual(1, endpoint.posts);
}

test "chatgpt login: a failed request can be tried again; a sign-in during it wins" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try env_of(arena, &tmp, "CHATGPT_ACCESS_TOKEN=another-access\n" ++
        "CHATGPT_REFRESH_TOKEN=old-refresh\nCHATGPT_CLIENT_ID=fake-client\n");
    var endpoint: Endpoint = .{ .env_path = path, .answer = "" };
    var input: RefreshInput = .{
        .env_path = path,
        .rejected = "another-access",
        .token_url = "http://127.0.0.1:1/token",
        .poster = endpoint.poster(),
    };
    try testing.expect(refresh(arena, io, input).failed == .none);
    endpoint.answer = "{\"error\":\"invalid_grant\"}";
    try testing.expect(refresh(arena, io, input).failed == .none);
    endpoint.answer = NEW_TOKENS;
    try testing.expectEqualStrings("new-access", refresh(arena, io, input).refreshed);
    try testing.expectEqual(3, endpoint.posts);
    endpoint.during = .{ .name = REFRESH_ENV, .value = "new-account-refresh" };
    endpoint.answer = "{\"access_token\":\"stale-answer\",\"refresh_token\":\"stale\"}";
    input.rejected = "new-access";
    try testing.expect(refresh(arena, io, input).failed == .none);
    const values = try env_file.load(arena, io, path);
    try testing.expectEqualStrings("new-access", values.get(ACCESS_ENV).?);
    try testing.expectEqualStrings("new-account-refresh", values.get(REFRESH_ENV).?);
}

test "chatgpt login: no refresh token, no client or no refused token sends no request" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try env_of(arena, &tmp, "CHATGPT_ACCESS_TOKEN=old-access\n" ++
        "CHATGPT_REFRESH_TOKEN=old-refresh\n");
    var endpoint: Endpoint = .{ .env_path = path };
    var input: RefreshInput = .{
        .env_path = path,
        .rejected = "old-access",
        .token_url = "http://127.0.0.1:1/token",
        .poster = endpoint.poster(),
    };
    try testing.expect(refresh(arena, io, input).failed == .none);
    _ = try env_of(arena, &tmp, "CHATGPT_ACCESS_TOKEN=old-access\nCHATGPT_CLIENT_ID=c\n");
    try testing.expect(refresh(arena, io, input).failed == .none);
    input.rejected = "";
    try testing.expect(refresh(arena, io, input).failed == .none);
    try testing.expectEqual(0, endpoint.posts);
}

test "chatgpt login: a held env lock gives its timeout text" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try env_of(arena, &tmp, "");
    var held = try env_file.lock(arena, io, path);
    defer held.release(io);
    var endpoint: Endpoint = .{ .env_path = path };
    const result = refresh(arena, io, .{
        .env_path = path,
        .rejected = "old-access",
        .token_url = "http://127.0.0.1:1/token",
        .poster = endpoint.poster(),
    });
    try testing.expectEqualStrings(
        "OAuth refresh: env lock timed out after 5 s",
        result.failed.text().?,
    );
    try testing.expectEqualStrings(
        "OAuth refresh: another ymir process is holding the token lock (timed out after 50 s)",
        Failure.refresh_lock_timeout.text().?,
    );
    try testing.expectEqual(null, Failure.none.text());
}

fn refresh_task(arena: Allocator, input: RefreshInput) Refresh {
    return refresh(arena, testing.io, input);
}

test "chatgpt login: two refreshes at once send one request" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var second_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer second_state.deinit();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try env_of(arena, &tmp, "CHATGPT_ACCESS_TOKEN=old-access\n" ++
        "CHATGPT_REFRESH_TOKEN=old-refresh\nCHATGPT_CLIENT_ID=fake-client\n");
    var endpoint: Endpoint = .{ .env_path = path, .delay_ms = 100 };
    const input: RefreshInput = .{
        .env_path = path,
        .rejected = "old-access",
        .token_url = "http://127.0.0.1:1/token",
        .poster = endpoint.poster(),
    };
    var first = try io.concurrent(refresh_task, .{ arena, input });
    var second = try io.concurrent(refresh_task, .{ second_state.allocator(), input });
    const results = [_]Refresh{ first.await(io), second.await(io) };
    for (results) |result| switch (result) {
        .adopted, .refreshed => |token| try testing.expectEqualStrings("new-access", token),
        .failed => return error.TestUnexpectedResult,
    };
    try testing.expectEqual(1, endpoint.posts);
    try testing.expect(endpoint.locks_right);
}

fn renew_task(
    chatgpt: *ChatgptLogin,
    link: transport.Link,
    buffer: []u8,
) ?adapter.Credential {
    return chatgpt.login().renew(link, .{ .secret = "old-access" }, buffer, .none);
}

test "chatgpt login: two runners refused at once renew with one token request" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try env_of(arena, &tmp, "CHATGPT_ACCESS_TOKEN=old-access\n" ++
        "CHATGPT_REFRESH_TOKEN=old-refresh\nCHATGPT_CLIENT_ID=fake-client\n");
    // One answer: a second token request would find no reply and fail its renewal.
    const replies = [_]fake.Reply{.{ .status = .{ .code = 200, .body = NEW_TOKENS } }};
    var server = try fake.Server.init(io, 0, &replies);
    defer server.deinit(io, gpa);
    var serving = try io.concurrent(fake.Server.serve, .{ &server, io, gpa });
    defer _ = serving.cancel(io) catch {};
    const token_url = try arena.print("http://127.0.0.1:{d}/oauth/token", .{server.port});
    // Each runner has its own login and its own HTTP client.
    var clients: [2]std.http.Client = @splat(.{ .allocator = gpa, .io = io });
    defer for (&clients) |*client| client.deinit();
    var detached: [2]std.Io.Group = @splat(.init);
    defer for (&detached) |*group| group.cancel(io);
    var lookups: [2]transport.Lookups = @splat(.{});
    var logins: [2]ChatgptLogin = @splat(.init(gpa, io, path));
    var buffers: [2][adapter.CREDENTIAL_BYTES_MAX]u8 = undefined;
    // The test holds the refresh lock until both runners wait for it: the renewals overlap.
    const lock_path = try arena.print("{s}.refresh-{s}.lock", .{ path, PROVIDER });
    var held = try FileLock.acquire(io, lock_path, 1_000);
    var tasks: [2]std.Io.Future(?adapter.Credential) = undefined;
    for (&tasks, &logins, 0..) |*task, *login_value, index| {
        login_value.token_url = token_url;
        const link: transport.Link = .{
            .client = &clients[index],
            .detached = &detached[index],
            .lookups = &lookups[index],
        };
        task.* = try io.concurrent(renew_task, .{ login_value, link, &buffers[index] });
    }
    try io.sleep(.fromMilliseconds(50), .awake);
    held.release(io);
    for (&tasks) |*task| {
        const fresh = task.await(io) orelse return error.TestUnexpectedResult;
        try testing.expectEqualStrings("new-access", fresh.secret);
    }
    try testing.expectEqual(1, server.served);
    try testing.expectEqual(1, server.bodies.items.len);
    try testing.expectEqualStrings(
        "grant_type=refresh_token&client_id=fake-client&refresh_token=old-refresh",
        server.bodies.items[0],
    );
}

test "chatgpt login: a token that ends soon is renewed before the request over HTTP" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const soon = try jwt(arena, now_s(io) + 60);
    const later = try jwt(arena, now_s(io) + 7200);
    const path = try env_of(arena, &tmp, try arena.print("CHATGPT_ACCESS_TOKEN={s}\n" ++
        "CHATGPT_REFRESH_TOKEN=old-refresh\nCHATGPT_CLIENT_ID=fake-client\n", .{soon}));
    const answer = try arena.print("{{\"access_token\":\"{s}\",\"expires_in\":7200}}", .{later});
    const replies = [_]fake.Reply{.{ .status = .{ .code = 200, .body = answer } }};
    var server = try fake.Server.init(io, 0, &replies);
    defer server.deinit(io, gpa);
    var serving = try io.concurrent(fake.Server.serve, .{ &server, io, gpa });
    defer _ = serving.cancel(io) catch {};
    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();
    var detached: std.Io.Group = .init;
    defer detached.cancel(io);
    var lookups: transport.Lookups = .{};
    const link: transport.Link = .{ .client = &client, .detached = &detached, .lookups = &lookups };
    var chatgpt: ChatgptLogin = .init(gpa, io, path);
    chatgpt.token_url = try arena.print("http://127.0.0.1:{d}/oauth/token", .{server.port});
    const handle = chatgpt.login();
    var buffer: [adapter.CREDENTIAL_BYTES_MAX]u8 = undefined;
    const prepared = handle.prepare(link, .{ .secret = soon }, &buffer, .none);
    try testing.expect(prepared.renewed);
    try testing.expectEqualStrings(later, prepared.credential.secret);
    try testing.expectEqual(1, server.served);
    try testing.expectEqualStrings(
        "grant_type=refresh_token&client_id=fake-client&refresh_token=old-refresh",
        server.bodies.items[0],
    );
    // The new token is far from its end: no request; the selection's old token is replaced.
    const again = handle.prepare(link, .{ .secret = soon }, &buffer, .none);
    try testing.expect(!again.renewed);
    try testing.expectEqualStrings(later, again.credential.secret);
    try testing.expectEqualStrings(later, (try env_file.load(arena, io, path)).get(ACCESS_ENV).?);
}
