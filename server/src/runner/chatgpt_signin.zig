//! The ChatGPT sign-in (provider `openai-chatgpt`), as the reference's Providers page runs it:
//! OAuth 2 authorization code with PKCE in the browser, the browser's answer to a listener on
//! 127.0.0.1:1455, then the token endpoint. The tokens go to ymir's env file, under its lock.
//! One sign-in runs at a time, on its own task; a client reads its state in
//! `x-ymir/providers/list`.

const ChatgptSignin = @This();

const std = @import("std");
const assert = std.debug.assert;
const env_file = @import("env_file.zig");
const ChatgptLogin = @import("chatgpt_login.zig");
const exchange = @import("../providers/exchange.zig");
const transport = @import("../providers/transport.zig");

const Allocator = std.mem.Allocator;
const net = std.Io.net;

/// The browser sign-in waits this long for its answer.
pub const WAIT_MS: u32 = 5 * 60_000;
/// The deadline of the token request.
pub const POST_TIMEOUT_MS: u32 = 30_000;
/// The most bytes of the browser's request line.
pub const REQUEST_BYTES_MAX = 8192;
/// The most connections that one sign-in serves.
pub const CONNECTIONS_MAX: u32 = 256;
pub const MESSAGE_BYTES_MAX = 512;
/// The most bytes of the token answer that a refusal shows.
pub const SHOWN_BYTES_MAX = 300;
pub const CLIENT_BYTES_MAX = 256;
/// The random bytes of the PKCE verifier and of the state.
const VERIFIER_BYTES = 32;
const STATE_BYTES = 16;
const b64url = std.base64.url_safe_no_pad;

pub const PAGE_SIGNED_IN = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\n" ++
    "Connection: close\r\n\r\n<html><body style=\"font-family:sans-serif\">Signed in. " ++
    "You can close this tab and go back to ymir.</body></html>";
pub const PAGE_NOT_FOUND = "HTTP/1.1 404 Not Found\r\nConnection: close\r\n\r\n";
pub const PORT_BUSY = "Port {d} is taken: another sign-in is open";
pub const TIMED_OUT = "The sign-in was not finished in the browser";
pub const MISMATCH = "the sign-in answer did not match";
pub const REFUSED = "The provider refused it ({s})";
pub const SAVE_FAILED = "Could not write {s}: {s}";
pub const SIGNED_IN = "Signed in to ChatGPT";

pub const PROVIDER = ChatgptLogin.PROVIDER;
/// The env file's names of the login: a sign-in writes them, a sign-out removes them.
pub const KEYS = [_][]const u8{
    ChatgptLogin.ACCESS_ENV,
    ChatgptLogin.REFRESH_ENV,
    ChatgptLogin.EXPIRES_ENV,
    ChatgptLogin.CLIENT_ENV,
};

pub const Phase = enum(u8) { none, waiting, signed_in, failed };

gpa: Allocator,
io: std.Io,
/// ymir's env file.
env_path: []const u8,
/// The ChatGPT login of this process: it forgets its token after a sign-in.
login: ?*ChatgptLogin = null,
token_url: []const u8 = ChatgptLogin.TOKEN_URL,
port: u16 = ChatgptLogin.PORT,
wait_ms: u32 = WAIT_MS,
/// Guards `phase`, `message_*` and `saved`: the task writes them.
mutex: std.Io.Mutex = .init,
phase: Phase = .none,
message_bytes: [MESSAGE_BYTES_MAX]u8 = undefined,
message_len: u32 = 0,
/// A sign-in saved its tokens: the owner reads the env file again (`take_saved`).
saved: bool = false,
/// The task of the sign-in that runs or ran; the owner's thread only.
task: ?std.Io.Future(void) = null,

/// What the task needs; the task frees it.
const Waiting = struct {
    listener: net.Server,
    verifier: [b64url.Encoder.calcSize(VERIFIER_BYTES)]u8,
    state: [b64url.Encoder.calcSize(STATE_BYTES)]u8,
    client_bytes: [CLIENT_BYTES_MAX]u8,
    client_len: u32,
    port: u16,

    fn client(waiting: *const Waiting) []const u8 {
        return waiting.client_bytes[0..waiting.client_len];
    }
};

pub fn init(gpa: Allocator, io: std.Io, env_path: []const u8) ChatgptSignin {
    return .{ .gpa = gpa, .io = io, .env_path = env_path };
}

pub fn deinit(signin: *ChatgptSignin) void {
    signin.stop();
    signin.* = undefined;
}

pub const Started = union(enum) { url: []const u8, failure: []const u8 };

/// Starts a sign-in (an older one stops): the URL the browser opens, or why it cannot start.
pub fn start(signin: *ChatgptSignin, arena: Allocator) Allocator.Error!Started {
    signin.stop();
    const io = signin.io;
    const values = try env_file.load(arena, io, signin.env_path);
    var client = values.get(ChatgptLogin.CLIENT_ENV) orelse "";
    if (client.len > CLIENT_BYTES_MAX) client = "";
    var address = net.IpAddress.parseIp4("127.0.0.1", signin.port) catch unreachable;
    var listener = address.listen(io, .{}) catch {
        const text = try arena.print(PORT_BUSY, .{signin.port});
        return signin.fail_start(arena, try arena.print(REFUSED, .{text}));
    };
    errdefer listener.deinit(io);
    const waiting = try signin.gpa.create(Waiting);
    errdefer signin.gpa.destroy(waiting);
    waiting.* = .{
        .listener = listener,
        .verifier = undefined,
        .state = undefined,
        .client_bytes = undefined,
        .client_len = @intCast(client.len),
        .port = listener.socket.address.getPort(),
    };
    @memcpy(waiting.client_bytes[0..client.len], client);
    var verifier_bytes: [VERIFIER_BYTES]u8 = undefined;
    var state_bytes: [STATE_BYTES]u8 = undefined;
    io.randomSecure(&verifier_bytes) catch io.random(&verifier_bytes);
    io.randomSecure(&state_bytes) catch io.random(&state_bytes);
    _ = b64url.Encoder.encode(&waiting.verifier, &verifier_bytes);
    _ = b64url.Encoder.encode(&waiting.state, &state_bytes);
    const url = try auth_url(arena, .{
        .client = client,
        .redirect = try redirect_of(arena, waiting.port),
        .challenge = &challenge_of(&waiting.verifier),
        .state = &waiting.state,
    });
    signin.set(.waiting, "");
    signin.task = io.concurrent(run, .{ signin, waiting }) catch {
        signin.gpa.destroy(waiting);
        listener.deinit(io);
        return signin.fail_start(arena, try arena.print(REFUSED, .{"no task can wait"}));
    };
    return .{ .url = url };
}

fn fail_start(signin: *ChatgptSignin, arena: Allocator, text: []const u8) Allocator.Error!Started {
    signin.set(.failed, text);
    return .{ .failure = try arena.dupe(u8, text) };
}

/// Stops the sign-in that waits; its phase goes back to none.
pub fn stop(signin: *ChatgptSignin) void {
    if (signin.task) |*task| {
        task.cancel(signin.io);
        signin.task = null;
    }
    signin.mutex.lockUncancelable(signin.io);
    defer signin.mutex.unlock(signin.io);
    if (signin.phase == .waiting) signin.phase = .none;
}

/// Stops the sign-in and forgets its outcome (a sign-out).
pub fn reset(signin: *ChatgptSignin) void {
    signin.stop();
    signin.set(.none, "");
    signin.mutex.lockUncancelable(signin.io);
    defer signin.mutex.unlock(signin.io);
    signin.saved = false;
}

pub const Status = struct { phase: Phase, message: []const u8 };

/// The phase and its text (in `arena`).
pub fn status(signin: *ChatgptSignin, arena: Allocator) Allocator.Error!Status {
    signin.mutex.lockUncancelable(signin.io);
    defer signin.mutex.unlock(signin.io);
    const message = try arena.dupe(u8, signin.message_bytes[0..signin.message_len]);
    return .{ .phase = signin.phase, .message = message };
}

/// True once after a sign-in saved its tokens.
pub fn take_saved(signin: *ChatgptSignin) bool {
    signin.mutex.lockUncancelable(signin.io);
    defer signin.mutex.unlock(signin.io);
    const saved = signin.saved;
    signin.saved = false;
    return saved;
}

fn set(signin: *ChatgptSignin, phase: Phase, text: []const u8) void {
    signin.mutex.lockUncancelable(signin.io);
    defer signin.mutex.unlock(signin.io);
    signin.phase = phase;
    const shown = text[0..@min(text.len, MESSAGE_BYTES_MAX)];
    @memcpy(signin.message_bytes[0..shown.len], shown);
    signin.message_len = @intCast(shown.len);
    if (phase == .signed_in) signin.saved = true;
}

/// The sign-in task: waits for the browser, then asks for the tokens and saves them.
fn run(signin: *ChatgptSignin, waiting: *Waiting) void {
    const io = signin.io;
    defer {
        waiting.listener.deinit(io);
        signin.gpa.destroy(waiting);
    }
    var arena_state: std.heap.ArenaAllocator = .init(signin.gpa);
    defer arena_state.deinit();
    const ended = signin.sign_in(arena_state.allocator(), waiting) catch |err| switch (err) {
        error.Canceled => return,
        error.OutOfMemory => Ended{ .failed = "out of memory" },
    };
    switch (ended) {
        .signed_in => {
            signin.set(.signed_in, SIGNED_IN);
            if (signin.login) |login| login.forget();
        },
        .failed => |text| signin.set(.failed, text),
    }
}

const Ended = union(enum) { signed_in, failed: []const u8 };

fn sign_in(
    signin: *ChatgptSignin,
    arena: Allocator,
    waiting: *Waiting,
) error{ Canceled, OutOfMemory }!Ended {
    const callback = try signin.wait_callback(arena, waiting) orelse
        return .{ .failed = try arena.print(REFUSED, .{TIMED_OUT}) };
    if (callback.failure.len > 0) {
        return .{ .failed = try arena.print(REFUSED, .{callback.failure}) };
    }
    if (!std.mem.eql(u8, callback.state, &waiting.state) or callback.code.len == 0) {
        return .{ .failed = try arena.print(REFUSED, .{MISMATCH}) };
    }
    const client = if (callback.client.len > 0) callback.client else waiting.client();
    const body = try code_body(arena, .{
        .client = client,
        .code = callback.code,
        .verifier = &waiting.verifier,
        .redirect = try redirect_of(arena, waiting.port),
    });
    const io = signin.io;
    var http_client: std.http.Client = .{ .allocator = signin.gpa, .io = io };
    defer http_client.deinit();
    var detached: std.Io.Group = .init;
    defer detached.cancel(io);
    var lookups: transport.Lookups = .{};
    const link: transport.Link = .{
        .client = &http_client,
        .detached = &detached,
        .lookups = &lookups,
    };
    const answer = try exchange.send(link, arena, .{
        .method = .POST,
        .url = signin.token_url,
        .content_type = "application/x-www-form-urlencoded",
        .body = body,
        .bytes_max = ChatgptLogin.ANSWER_BYTES_MAX,
        .timeout_ms = POST_TIMEOUT_MS,
    });
    const reply = switch (answer) {
        .failure => |text| return .{ .failed = try arena.print(REFUSED, .{text}) },
        .reply => |reply| reply,
    };
    if (reply.status < 200 or reply.status >= 300) {
        const trimmed = std.mem.trim(u8, reply.body, " \t\r\n");
        const shown = trimmed[0..@min(trimmed.len, SHOWN_BYTES_MAX)];
        return .{ .failed = try arena.print(REFUSED, .{shown}) };
    }
    const tokens = try ChatgptLogin.tokens_parse(arena, reply.body);
    if (tokens.failure.len > 0 or tokens.access.len == 0) {
        const why = if (tokens.failure.len > 0) tokens.failure else "no token";
        return .{ .failed = try arena.print(REFUSED, .{why}) };
    }
    const lifetime = if (tokens.expires_in > 0)
        tokens.expires_in
    else
        ChatgptLogin.LIFETIME_DEFAULT_S;
    const expires = try arena.print("{d}", .{ChatgptLogin.now_s(io) + lifetime});
    var changes: [4]env_file.Change = undefined;
    var count: u32 = 0;
    changes[count] = .{ .name = ChatgptLogin.ACCESS_ENV, .value = tokens.access };
    count += 1;
    if (tokens.refresh.len > 0) {
        changes[count] = .{ .name = ChatgptLogin.REFRESH_ENV, .value = tokens.refresh };
        count += 1;
    }
    if (client.len > 0) {
        changes[count] = .{ .name = ChatgptLogin.CLIENT_ENV, .value = client };
        count += 1;
    }
    changes[count] = .{ .name = ChatgptLogin.EXPIRES_ENV, .value = expires };
    count += 1;
    _ = env_file.write(arena, io, signin.env_path, changes[0..count]) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => |other| return .{
            .failed = try arena.print(SAVE_FAILED, .{ signin.env_path, @errorName(other) }),
        },
    };
    return .signed_in;
}

/// The browser's answer, in `arena`; null when none came in time.
fn wait_callback(
    signin: *ChatgptSignin,
    arena: Allocator,
    waiting: *Waiting,
) error{ Canceled, OutOfMemory }!?Callback {
    const io = signin.io;
    var buffer: [2]Race = undefined;
    var select: std.Io.Select(Race) = .init(io, &buffer);
    defer select.cancelDiscard();
    select.async(.timeout, sleep_ms, .{ io, signin.wait_ms });
    const slot = try arena.create(Slot);
    for (0..CONNECTIONS_MAX) |_| {
        select.concurrent(.accepted, accept_one, .{ &waiting.listener, io, slot }) catch
            return null;
        switch (try select.await()) {
            .timeout => return null,
            .accepted => |accepted| switch (accepted) {
                .canceled => return error.Canceled,
                .other => {},
                .callback => |callback| return try callback.dupe(arena),
            },
        }
    }
    return null;
}

const Race = union(enum) { accepted: Accepted, timeout: std.Io.Cancelable!void };

const Accepted = union(enum) {
    /// The callback, its texts in the slot.
    callback: Callback,
    /// Another request, or a connection that failed.
    other,
    canceled,
};

const Slot = struct {
    line: [REQUEST_BYTES_MAX]u8,
    decoded: [REQUEST_BYTES_MAX]u8,
};

fn sleep_ms(io: std.Io, ms: u32) std.Io.Cancelable!void {
    return io.sleep(.fromMilliseconds(ms), .awake);
}

/// Serves one connection: the page of the callback, or "not found" for another request.
fn accept_one(listener: *net.Server, io: std.Io, slot: *Slot) Accepted {
    const stream = listener.accept(io) catch |err| switch (err) {
        error.Canceled => return .canceled,
        else => return .other,
    };
    defer stream.close(io);
    var reader = stream.reader(io, &slot.line);
    const line = reader.interface.takeDelimiter('\n') catch return .other;
    const callback = callback_parse(line orelse return .other, &slot.decoded);
    var out_buffer: [256]u8 = undefined;
    var writer = stream.writer(io, &out_buffer);
    const page = if (callback != null) PAGE_SIGNED_IN else PAGE_NOT_FOUND;
    writer.interface.writeAll(page) catch {};
    writer.interface.flush() catch {};
    return if (callback) |found| .{ .callback = found } else .other;
}

/// The values of the callback's query.
pub const Callback = struct {
    code: []const u8 = "",
    state: []const u8 = "",
    client: []const u8 = "",
    /// `error`, with `: error_description` when there is one.
    failure: []const u8 = "",

    fn dupe(callback: Callback, arena: Allocator) Allocator.Error!Callback {
        return .{
            .code = try arena.dupe(u8, callback.code),
            .state = try arena.dupe(u8, callback.state),
            .client = try arena.dupe(u8, callback.client),
            .failure = try arena.dupe(u8, callback.failure),
        };
    }
};

/// The browser's request line (`GET /auth/callback?code=…&state=… HTTP/1.1`): its query
/// values, decoded into `decoded` (at least as long as `request`); null for another request.
pub fn callback_parse(request: []const u8, decoded: []u8) ?Callback {
    assert(decoded.len >= request.len);
    const end = std.mem.findAny(u8, request, "\r\n") orelse request.len;
    var parts = std.mem.splitScalar(u8, request[0..end], ' ');
    const method = parts.next() orelse return null;
    const target = parts.next() orelse return null;
    if (!std.mem.eql(u8, method, "GET")) return null;
    const path, const query = std.mem.cutScalar(u8, target, '?') orelse return null;
    if (!std.mem.eql(u8, path, "/auth/callback")) return null;
    var callback: Callback = .{};
    var used: usize = 0;
    var description: []const u8 = "";
    var pairs = std.mem.splitScalar(u8, query, '&');
    while (pairs.next()) |pair| {
        const name, const raw = std.mem.cutScalar(u8, pair, '=') orelse continue;
        const value = url_decode(decoded[used..], raw);
        used += value.len;
        if (std.mem.eql(u8, name, "code")) {
            callback.code = value;
        } else if (std.mem.eql(u8, name, "state")) {
            callback.state = value;
        } else if (std.mem.eql(u8, name, "client_id")) {
            callback.client = value;
        } else if (std.mem.eql(u8, name, "error")) {
            callback.failure = value;
        } else if (std.mem.eql(u8, name, "error_description")) {
            if (callback.failure.len > 0) description = value;
        }
    }
    if (description.len > 0) {
        // "error: description", after the decoded values.
        const joined = decoded[used..][0 .. callback.failure.len + 2 + description.len];
        @memmove(joined[0..callback.failure.len], callback.failure);
        @memcpy(joined[callback.failure.len..][0..2], ": ");
        @memmove(joined[callback.failure.len + 2 ..], description);
        callback.failure = joined;
    }
    return callback;
}

/// `%XX` and `+` (a space) decoded into `out`; a broken escape stays as it is.
fn url_decode(out: []u8, text: []const u8) []const u8 {
    assert(out.len >= text.len);
    var len: usize = 0;
    var index: usize = 0;
    while (index < text.len) : (index += 1) {
        const byte = text[index];
        if (byte == '+') {
            out[len] = ' ';
        } else if (byte == '%' and index + 2 < text.len and
            hex(text[index + 1]) != null and hex(text[index + 2]) != null)
        {
            out[len] = hex(text[index + 1]).? * 16 + hex(text[index + 2]).?;
            index += 2;
        } else out[len] = byte;
        len += 1;
    }
    return out[0..len];
}

fn hex(byte: u8) ?u8 {
    return switch (byte) {
        '0'...'9' => byte - '0',
        'a'...'f' => byte - 'a' + 10,
        'A'...'F' => byte - 'A' + 10,
        else => null,
    };
}

/// `http://127.0.0.1:<port>/auth/callback`.
pub fn redirect_of(arena: Allocator, port: u16) Allocator.Error![]const u8 {
    return arena.print("http://127.0.0.1:{d}/auth/callback", .{port});
}

/// PKCE S256: the base64url SHA-256 of the verifier.
pub fn challenge_of(verifier: []const u8) [b64url.Encoder.calcSize(32)]u8 {
    var sum: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(verifier, &sum, .{});
    var out: [b64url.Encoder.calcSize(32)]u8 = undefined;
    _ = b64url.Encoder.encode(&out, &sum);
    return out;
}

pub const UrlInput = struct {
    /// A registered client id; empty the first time (dynamic registration).
    client: []const u8,
    redirect: []const u8,
    challenge: []const u8,
    state: []const u8,
};

/// The browser's sign-in URL.
pub fn auth_url(arena: Allocator, input: UrlInput) Allocator.Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    const client = if (input.client.len > 0) input.client else ChatgptLogin.DYNAMIC_CLIENT;
    auth_url_write(w, input, client) catch return error.OutOfMemory;
    return out.written();
}

fn auth_url_write(
    w: *std.Io.Writer,
    input: UrlInput,
    client: []const u8,
) std.Io.Writer.Error!void {
    const encode = ChatgptLogin.url_encode;
    try w.print("{s}?response_type=code&client_id=", .{ChatgptLogin.AUTHORIZE_URL});
    try encode(w, client);
    if (input.client.len == 0) try w.writeAll("&agent_name_hint=ymir");
    try w.writeAll("&redirect_uri=");
    try encode(w, input.redirect);
    try w.writeAll("&scope=");
    try encode(w, ChatgptLogin.SCOPE);
    try w.writeAll("&resource=");
    try encode(w, ChatgptLogin.RESOURCE);
    try w.writeAll("&state=");
    try encode(w, input.state);
    try w.writeAll("&code_challenge=");
    try encode(w, input.challenge);
    try w.writeAll("&code_challenge_method=S256");
}

pub const CodeInput = struct {
    client: []const u8,
    code: []const u8,
    verifier: []const u8,
    redirect: []const u8,
};

/// The form body of the code's token request.
pub fn code_body(arena: Allocator, input: CodeInput) Allocator.Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    ChatgptLogin.form(&out.writer, &.{
        .{ "grant_type", "authorization_code" },
        .{ "client_id", input.client },
        .{ "code", input.code },
        .{ "code_verifier", input.verifier },
        .{ "redirect_uri", input.redirect },
        .{ "resource", ChatgptLogin.RESOURCE },
    }) catch return error.OutOfMemory;
    return out.written();
}

const testing = std.testing;
const fake = @import("../providers/fake.zig");

test "chatgpt signin: the URL registers ymir the first time, then names its client" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const input: UrlInput = .{
        .client = "",
        .redirect = "http://127.0.0.1:1455/auth/callback",
        .challenge = "ch",
        .state = "st",
    };
    try testing.expectEqualStrings("https://auth.openai.com/oauth/authorize?response_type=code" ++
        "&client_id=dynamic_agent_client&agent_name_hint=ymir" ++
        "&redirect_uri=http%3A%2F%2F127.0.0.1%3A1455%2Fauth%2Fcallback" ++
        "&scope=openid%20profile%20email%20offline_access%20resource.invoke%20" ++
        "chatgpt.tokens.use.direct&resource=https%3A%2F%2Fapi.openai.com%2Fv1" ++
        "&state=st&code_challenge=ch&code_challenge_method=S256", try auth_url(arena, input));
    var named = input;
    named.client = "app_1";
    const url = try auth_url(arena, named);
    try testing.expect(std.mem.find(u8, url, "&client_id=app_1&redirect_uri=") != null);
    try testing.expect(std.mem.find(u8, url, "agent_name_hint") == null);
    // RFC 7636, appendix B.
    const verifier = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk";
    const challenge = challenge_of(verifier);
    try testing.expectEqualStrings("E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM", &challenge);
}

test "chatgpt signin: the callback gives its values; another request gives none" {
    var decoded: [256]u8 = undefined;
    const line = "GET /auth/callback?code=a%2Fb&state=s+1&client_id=app_2&x HTTP/1.1\r";
    const callback = callback_parse(line, &decoded).?;
    try testing.expectEqualStrings("a/b", callback.code);
    try testing.expectEqualStrings("s 1", callback.state);
    try testing.expectEqualStrings("app_2", callback.client);
    try testing.expectEqualStrings("", callback.failure);
    const refused = callback_parse(
        "GET /auth/callback?error=access_denied&error_description=no%20thanks HTTP/1.1",
        &decoded,
    ).?;
    try testing.expectEqualStrings("access_denied: no thanks", refused.failure);
    // A description before its error does not join it.
    const bare = "GET /auth/callback?error_description=x&error=e HTTP/1.1";
    try testing.expectEqualStrings("e", callback_parse(bare, &decoded).?.failure);
    // A broken escape stays as it is.
    const broken = callback_parse("GET /auth/callback?code=%4 H", &decoded).?;
    try testing.expectEqualStrings("%4", broken.code);
    try testing.expectEqual(null, callback_parse("GET /favicon.ico HTTP/1.1", &decoded));
    try testing.expectEqual(null, callback_parse("GET /auth/callback HTTP/1.1", &decoded));
    try testing.expectEqual(null, callback_parse("POST /auth/callback?code=c HTTP/1.1", &decoded));
    try testing.expectEqual(null, callback_parse("", &decoded));
}

test "chatgpt signin: the code's token request is a form" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const body = try code_body(arena_state.allocator(), .{
        .client = "app_1",
        .code = "c/1",
        .verifier = "v",
        .redirect = "http://127.0.0.1:1455/auth/callback",
    });
    try testing.expectEqualStrings("grant_type=authorization_code&client_id=app_1&code=c%2F1" ++
        "&code_verifier=v&redirect_uri=http%3A%2F%2F127.0.0.1%3A1455%2Fauth%2Fcallback" ++
        "&resource=https%3A%2F%2Fapi.openai.com%2Fv1", body);
}

/// A sign-in on a free port against `token_url`, with its env file in `tmp`.
fn test_signin(
    arena: Allocator,
    tmp: *testing.TmpDir,
    token_url: []const u8,
) !ChatgptSignin {
    const base = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const path = try std.fs.path.join(arena, &.{ base, "env" });
    var signin: ChatgptSignin = .init(testing.allocator, testing.io, path);
    signin.port = 0;
    signin.token_url = token_url;
    return signin;
}

/// Sends the browser's request to the callback of the sign-in of `url` with `query`.
fn browse(arena: Allocator, url: []const u8, query: []const u8) !exchange.Reply {
    return browse_path(arena, url, "/auth/callback", query);
}

/// Sends the browser's request for `path?query` to the listener of the sign-in of `url`.
fn browse_path(
    arena: Allocator,
    url: []const u8,
    path: []const u8,
    query: []const u8,
) !exchange.Reply {
    const io = testing.io;
    const redirect_start = std.mem.find(u8, url, "redirect_uri=").? + "redirect_uri=".len;
    const redirect_end = std.mem.findScalarPos(u8, url, redirect_start, '&').?;
    var decoded: [256]u8 = undefined;
    const redirect = url_decode(&decoded, url[redirect_start..redirect_end]);
    const origin = redirect[0 .. redirect.len - "/auth/callback".len];
    var client: std.http.Client = .{ .allocator = testing.allocator, .io = io };
    defer client.deinit();
    var detached: std.Io.Group = .init;
    defer detached.cancel(io);
    var lookups: transport.Lookups = .{};
    const link: transport.Link = .{ .client = &client, .detached = &detached, .lookups = &lookups };
    const answer = try exchange.send(link, arena, .{
        .method = .GET,
        .url = try arena.print("{s}{s}?{s}", .{ origin, path, query }),
        .bytes_max = 4096,
        .timeout_ms = 5_000,
    });
    return switch (answer) {
        .reply => |reply| reply,
        .failure => |text| {
            std.log.err("browse: {s}", .{text});
            return error.TestUnexpectedResult;
        },
    };
}

fn state_of(url: []const u8) []const u8 {
    const start_at = std.mem.find(u8, url, "&state=").? + "&state=".len;
    return url[start_at..std.mem.findScalarPos(u8, url, start_at, '&').?];
}

test "chatgpt signin: the browser's code gives tokens in the env file" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const answer = "{\"access_token\":\"new-access\",\"refresh_token\":\"new-refresh\"," ++
        "\"expires_in\":7200}";
    const replies = [_]fake.Reply{.{ .status = .{ .code = 200, .body = answer } }};
    var server = try fake.Server.init(io, 0, &replies);
    defer server.deinit(io, gpa);
    var serving = try io.concurrent(fake.Server.serve, .{ &server, io, gpa });
    defer _ = serving.cancel(io) catch {};
    const token_url = try arena.print("http://127.0.0.1:{d}/oauth/token", .{server.port});
    var signin = try test_signin(arena, &tmp, token_url);
    defer signin.deinit();
    const url = (try signin.start(arena)).url;
    try testing.expectEqual(Phase.waiting, (try signin.status(arena)).phase);
    // Another request gets "not found" and the sign-in waits on.
    const other = try browse_path(arena, url, "/favicon.ico", "x=1");
    try testing.expectEqual(404, other.status);
    const reply = try browse(arena, url, try arena.print(
        "code=the-code&state={s}&client_id=app_new",
        .{state_of(url)},
    ));
    try testing.expectEqual(200, reply.status);
    try testing.expect(std.mem.find(u8, reply.body, "Signed in.") != null);
    signin.task.?.await(io);
    signin.task = null;
    const done = try signin.status(arena);
    try testing.expectEqual(Phase.signed_in, done.phase);
    try testing.expectEqualStrings(SIGNED_IN, done.message);
    try testing.expect(signin.take_saved());
    try testing.expect(!signin.take_saved());
    const values = try env_file.load(arena, io, signin.env_path);
    try testing.expectEqualStrings("new-access", values.get(ChatgptLogin.ACCESS_ENV).?);
    try testing.expectEqualStrings("new-refresh", values.get(ChatgptLogin.REFRESH_ENV).?);
    try testing.expectEqualStrings("app_new", values.get(ChatgptLogin.CLIENT_ENV).?);
    const expires = try std.fmt.parseInt(i64, values.get(ChatgptLogin.EXPIRES_ENV).?, 10);
    try testing.expect(expires > ChatgptLogin.now_s(io) + 7000);
    const sent = server.bodies.items[0];
    try testing.expect(std.mem.startsWith(u8, sent, "grant_type=authorization_code" ++
        "&client_id=app_new&code=the-code&code_verifier="));
}

test "chatgpt signin: a wrong state, a refused token or no answer in time fails" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const replies = [_]fake.Reply{
        .{ .status = .{ .code = 400, .body = "{\"error\":\"invalid_grant\"}" } },
        .{ .status = .{ .code = 200, .body = "{\"error\":\"invalid_grant\"}" } },
    };
    var server = try fake.Server.init(io, 0, &replies);
    defer server.deinit(io, gpa);
    var serving = try io.concurrent(fake.Server.serve, .{ &server, io, gpa });
    defer _ = serving.cancel(io) catch {};
    const token_url = try arena.print("http://127.0.0.1:{d}/oauth/token", .{server.port});
    var signin = try test_signin(arena, &tmp, token_url);
    defer signin.deinit();
    const expected = [_][]const u8{
        "The provider refused it (the sign-in answer did not match)",
        "The provider refused it ({\"error\":\"invalid_grant\"})",
        "The provider refused it (invalid_grant)",
        "The provider refused it (access_denied)",
    };
    for (expected, 0..) |text, index| {
        const url = (try signin.start(arena)).url;
        const query = switch (index) {
            0 => "code=c&state=wrong",
            3 => "error=access_denied",
            else => try arena.print("code=c&state={s}", .{state_of(url)}),
        };
        _ = try browse(arena, url, query);
        signin.task.?.await(io);
        signin.task = null;
        const ended = try signin.status(arena);
        try testing.expectEqual(Phase.failed, ended.phase);
        try testing.expectEqualStrings(text, ended.message);
        try testing.expect(!signin.take_saved());
    }
    try testing.expectEqual(2, server.served);
    // No answer in time.
    signin.wait_ms = 20;
    _ = try signin.start(arena);
    signin.task.?.await(io);
    signin.task = null;
    const timed_out = try signin.status(arena);
    const timeout_text = "The provider refused it (" ++ TIMED_OUT ++ ")";
    try testing.expectEqualStrings(timeout_text, timed_out.message);
    // Nothing was saved.
    const values = try env_file.load(arena, io, signin.env_path);
    try testing.expectEqual(null, values.get(ChatgptLogin.ACCESS_ENV));
}

test "chatgpt signin: a taken port fails at the start; stop ends the wait" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var signin = try test_signin(arena, &tmp, "http://127.0.0.1:9/oauth/token");
    defer signin.deinit();
    var address = try net.IpAddress.parseIp4("127.0.0.1", 0);
    var taken = try address.listen(io, .{});
    defer taken.deinit(io);
    signin.port = taken.socket.address.getPort();
    const started = try signin.start(arena);
    const busy = try arena.print("The provider refused it (Port {d} is taken: another sign-in " ++
        "is open)", .{signin.port});
    try testing.expectEqualStrings(busy, started.failure);
    try testing.expectEqual(Phase.failed, (try signin.status(arena)).phase);
    try testing.expectEqual(null, signin.task);
    // A wait that stops goes back to none, with no task.
    signin.port = 0;
    _ = (try signin.start(arena)).url;
    signin.stop();
    try testing.expectEqual(Phase.none, (try signin.status(arena)).phase);
    try testing.expectEqual(null, signin.task);
}
