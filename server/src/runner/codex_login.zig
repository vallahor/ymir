//! The Codex login (provider `openai-codex`): the Codex CLI's own login, asked from
//! `codex app-server` over stdio and kept in memory only. ymir never refreshes the token itself
//! and never opens `auth.json`: renewal asks `codex app-server` once with `refreshToken: true`
//! under the cross-process writer lock `<temp>/ymir-codex-login.lock`, at most once per
//! 5 minutes.

const CodexLogin = @This();

const std = @import("std");
const builtin = @import("builtin");
const Document = @import("../wire/document.zig");
const WriterLock = @import("../session/lock.zig").WriterLock;
const transport = @import("../providers/transport.zig");
const Login = @import("../agent/login.zig");
const adapter = @import("../providers/adapter.zig");
const chatgpt_login = @import("chatgpt_login.zig");
const claude_login = @import("claude_login.zig");
const safe_root = @import("safe_root");

const Allocator = std.mem.Allocator;

pub const PROVIDER = "openai-codex";
/// A token of the user's own: it wins over the Codex CLI login and is never renewed.
pub const TOKEN_ENV = "YMIR_CODEX_ACCESS_TOKEN";
/// Another program than `codex` on PATH answers `getAuthStatus` (tests).
pub const EXE_ENV = "YMIR_CODEX_EXE";
pub const LOCK_NAME = "ymir-codex-login.lock";

/// A JWT that ends this soon counts as expired: it must not end during a request.
pub const EARLY_S: i64 = 60;
/// One renewal at most this often: a renewal that did not help is not tried again at once.
pub const RENEW_GAP_MS: i64 = 5 * 60_000;
/// The longest wait for another process's renewal.
pub const RENEW_WAIT_MS: u32 = 60_000;
pub const LOCK_TRY_MS: u32 = 100;
/// The longest `codex app-server` request.
pub const RUN_TIMEOUT_MS: u32 = 30_000;
pub const OUTPUT_BYTES_MAX: u32 = 256 << 10;
pub const READ_STEP_BYTES: usize = 4096;
pub const LINES_MAX: u32 = 4096;

pub const EXPIRED_NOTE = "The Codex login expired: asking Codex to renew it…";
pub const REFUSED_NOTE = "The Codex login was refused: asking Codex to renew it…";
pub const RENEW_FAILED = "Codex login renewal failed";

const INITIALIZE_LINE =
    "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\"," ++
    "\"params\":{\"clientInfo\":{\"name\":\"ymir\",\"title\":\"ymir\",\"version\":\"0.1.0\"}}}\n";
const INITIALIZED_LINE = "{\"jsonrpc\":\"2.0\",\"method\":\"initialized\"}\n";
const AUTH_STATUS_READ_LINE =
    "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"getAuthStatus\"," ++
    "\"params\":{\"includeToken\":true,\"refreshToken\":false}}\n";
const AUTH_STATUS_REFRESH_LINE =
    "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"getAuthStatus\"," ++
    "\"params\":{\"includeToken\":true,\"refreshToken\":true}}\n";

/// Known `authMethod` kinds reported by `codex app-server`.
pub const AuthMethod = enum {
    chatgpt,
    chatgpt_auth_tokens,
    api_key,
};

const AUTH_METHODS: std.StaticStringMap(AuthMethod) = .initComptime(.{
    .{ "chatgpt", .chatgpt },
    .{ "chatgptAuthTokens", .chatgpt_auth_tokens },
    .{ "apikey", .api_key },
    .{ "apiKey", .api_key },
});

/// Why the login gives no token. No text holds credential bytes.
pub const Failure = enum {
    unavailable,
    missing_cli,
    test_harness,
    no_login,
    api_key,
    expired,

    pub fn text(failure: Failure) []const u8 {
        return switch (failure) {
            .unavailable => "Codex CLI login is unavailable: sign in with Codex (codex login), " ++
                "or set YMIR_CODEX_ACCESS_TOKEN in Settings → Providers",
            .missing_cli => "Codex CLI was not found: install Codex, or set " ++
                "YMIR_CODEX_ACCESS_TOKEN in Settings → Providers",
            .test_harness => safe_root.describe(error.HarnessAccountEffect),
            .no_login => "No Codex login found; sign in with Codex (codex login)",
            .api_key => "The Codex login is an API key, not a ChatGPT login; " ++
                "sign in with Codex (codex login)",
            .expired => RENEW_FAILED,
        };
    }
};

/// The token (in the caller's scratch memory), or why there is none.
pub const Read = union(enum) {
    token: []const u8,
    failure: Failure,
};

/// The raw `getAuthStatus` JSON-RPC response line from `codex app-server`, or a run failure.
pub const RunResult = union(enum) {
    output: []const u8,
    failed,
};

/// Runs `codex app-server` in folder `cwd` and returns the `getAuthStatus` JSON-RPC reply line.
pub const AppServerRun = struct {
    context: ?*anyopaque = null,
    run_fn: *const fn (
        context: ?*anyopaque,
        scratch: Allocator,
        io: std.Io,
        argv: []const []const u8,
        cwd: []const u8,
        refresh_token: bool,
    ) RunResult,
};

/// The `codex app-server` runs that a test build refused: a test never starts `codex` for a real
/// login. Each test injects its own fake runner.
pub var test_refused_runs: std.atomic.Value(u32) = .init(0);

gpa: Allocator,
io: std.Io,
/// `$YMIR_CODEX_ACCESS_TOKEN` when present in the environment; wins over `codex` and never renews.
token_override: []const u8 = "",
/// `$YMIR_CODEX_EXE`; empty: `codex` on PATH.
exe: []const u8 = "",
app_server_run: AppServerRun = .{ .run_fn = run_app_server },
path_env: []const u8 = "",
/// The child's working folder and the folder of its lock.
temp_dir: []const u8 = "/tmp",
account_effect_allowed: bool = true,
/// One renewal at a time: the agents of one process share the login.
mutex: std.Io.Mutex = .init,
/// Milliseconds of the last renewal; 0: none.
renew_at_ms: std.atomic.Value(i64) = .init(0),
/// The last renewal's result (under `mutex`).
renew_ok: bool = false,

/// The strings stay views of `environ`, which outlives the login.
pub fn init(gpa: Allocator, io: std.Io, environ: *const std.process.Environ.Map) CodexLogin {
    const temp_env = if (builtin.os.tag == .windows) "TEMP" else "TMPDIR";
    const temp = environ.get(temp_env) orelse "";
    const account_effect_allowed = if (safe_root.check_account_effect(environ)) |_|
        true
    else |_|
        false;
    return .{
        .gpa = gpa,
        .io = io,
        .token_override = environ.get(TOKEN_ENV) orelse "",
        .exe = environ.get(EXE_ENV) orelse "",
        .path_env = environ.get("PATH") orelse "",
        .temp_dir = if (temp.len > 0) temp else "/tmp",
        .account_effect_allowed = account_effect_allowed,
    };
}

/// The login of the agent's requests. The caller gives it only where no env-file token
/// (`TOKEN_ENV`) is set.
pub fn login(codex: *CodexLogin) Login {
    return .{ .context = codex, .prepare_fn = prepare, .renew_fn = renew };
}

fn prepare(
    context: *anyopaque,
    link: transport.Link,
    current: adapter.Credential,
    buffer: []u8,
    note: Login.Note,
) Login.Prepared {
    _ = link;
    const codex: *CodexLogin = @ptrCast(@alignCast(context));
    var arena: std.heap.ArenaAllocator = .init(codex.gpa);
    defer arena.deinit();
    const step = codex.credential_step(arena.allocator(), note) catch |err| switch (err) {
        error.OutOfMemory => return .{ .credential = current, .failure = "out of memory" },
    };
    switch (step.read) {
        .token => |token| {
            const fresh = copy(buffer, token) orelse return .{
                .credential = current,
                .failure = Failure.unavailable.text(),
                .renewed = step.renewed,
            };
            return .{ .credential = fresh, .renewed = step.renewed };
        },
        .failure => |failure| return .{
            .credential = current,
            .failure = failure.text(),
            .renewed = step.renewed,
        },
    }
}

fn renew(
    context: *anyopaque,
    link: transport.Link,
    rejected: adapter.Credential,
    buffer: []u8,
    note: Login.Note,
) ?adapter.Credential {
    _ = link;
    const codex: *CodexLogin = @ptrCast(@alignCast(context));
    if (!codex.account_effect_allowed) {
        log_refusal(Failure.test_harness.text());
        return null;
    }
    if (codex.token_override.len > 0) return null;
    note.send(.info, REFUSED_NOTE);
    var arena: std.heap.ArenaAllocator = .init(codex.gpa);
    defer arena.deinit();
    const found = codex.renew_internal(
        arena.allocator(),
        true,
        rejected.secret,
        false,
    ) catch |err| switch (err) {
        error.OutOfMemory => return null,
    };
    switch (found) {
        .token => |token| return copy(buffer, token) orelse blk: {
            note.send(.@"error", RENEW_FAILED);
            break :blk null;
        },
        .failure => {
            note.send(.@"error", RENEW_FAILED);
            return null;
        },
    }
}

const Step = struct {
    read: Read,
    renewed: bool = false,
};

fn credential_step(
    codex: *CodexLogin,
    scratch: Allocator,
    note: Login.Note,
) Allocator.Error!Step {
    const first = try codex.read(scratch);
    switch (first) {
        .token => return .{ .read = first },
        .failure => |failure| if (failure != .expired) return .{ .read = first },
    }
    note.send(.info, EXPIRED_NOTE);
    const refreshed = try codex.renew_internal(scratch, false, "", true);
    switch (refreshed) {
        .token => return .{ .read = refreshed, .renewed = true },
        .failure => {
            note.send(.@"error", RENEW_FAILED);
            return .{ .read = first, .renewed = true };
        },
    }
}

/// The login's token; an expired login is renewed once first, with a note for the user.
pub fn credential(
    codex: *CodexLogin,
    scratch: Allocator,
    note: Login.Note,
) Allocator.Error!Read {
    return (try codex.credential_step(scratch, note)).read;
}

/// Source order: `YMIR_CODEX_ACCESS_TOKEN` wins and is never renewed; else `codex app-server`.
pub fn read(codex: *CodexLogin, scratch: Allocator) Allocator.Error!Read {
    if (!codex.account_effect_allowed) return .{ .failure = .test_harness };
    if (codex.token_override.len > 0) {
        if (!valid_token(codex.token_override)) return .{ .failure = .unavailable };
        return .{ .token = codex.token_override };
    }
    return codex.query_app_server(scratch, false);
}

/// Asks `codex app-server` to renew its login (`refreshToken: true`) once under the cross-process
/// lock `<temp>/ymir-codex-login.lock`, at most once per 5 minutes. `refused`: the provider
/// refused a token that had not expired yet.
pub fn renew_login(codex: *CodexLogin, refused: bool) bool {
    var arena: std.heap.ArenaAllocator = .init(codex.gpa);
    defer arena.deinit();
    const result = codex.renew_internal(arena.allocator(), refused, "", false) catch return false;
    return result == .token;
}

fn renew_internal(
    codex: *CodexLogin,
    scratch: Allocator,
    refused: bool,
    rejected: []const u8,
    already_expired: bool,
) Allocator.Error!Read {
    if (!codex.account_effect_allowed) {
        log_refusal(Failure.test_harness.text());
        return .{ .failure = .test_harness };
    }
    if (codex.token_override.len > 0) return .{ .failure = .unavailable };

    const io = codex.io;
    const seen = codex.renew_at_ms.load(.acquire);
    codex.mutex.lockUncancelable(io);
    defer codex.mutex.unlock(io);

    // Subagents that meet the same login wait here; the first one's renewal answers them.
    if (codex.renew_at_ms.load(.acquire) != seen) {
        if (!codex.renew_ok) return .{ .failure = .expired };
        return codex.read(scratch);
    }
    if (!refused and !already_expired) {
        const current = try codex.query_app_server(scratch, false);
        if (current == .token) return current;
    }

    const now = claude_login.now_ms(io);
    if (seen != 0 and now - seen < RENEW_GAP_MS) return .{ .failure = .expired };
    codex.renew_at_ms.store(now, .release);
    codex.renew_ok = false;

    var lock_arena_state: std.heap.ArenaAllocator = .init(codex.gpa);
    defer lock_arena_state.deinit();
    const lock_arena = lock_arena_state.allocator();
    const temp = std.mem.trimEnd(u8, codex.temp_dir, "/");
    const lock_path = try std.mem.concat(lock_arena, u8, &.{ temp, "/", LOCK_NAME });

    // Other processes share the Codex login: one refresh at a time so rotated refresh tokens do
    // not race and sign each other out.
    var lock: ?WriterLock = null;
    defer if (lock) |*held| held.release();
    var waited = false;
    const max_tries: u32 = RENEW_WAIT_MS / LOCK_TRY_MS;
    for (0..max_tries) |_| {
        if (WriterLock.acquire(codex.gpa, io, lock_path)) |taken| {
            lock = taken;
            break;
        } else |err| switch (err) {
            error.Busy, error.OutOfMemory => {},
        }
        waited = true;
        io.sleep(.fromMilliseconds(LOCK_TRY_MS), .awake) catch |err| switch (err) {
            error.Canceled => return .{ .failure = .expired },
        };
    }
    if (lock == null) {
        if (!refused) {
            const checked = try codex.query_app_server(scratch, false);
            if (checked == .token) {
                codex.renew_ok = true;
                return checked;
            }
        }
        return .{ .failure = .expired };
    }

    if (waited) {
        const checked = try codex.query_app_server(scratch, false);
        switch (checked) {
            .token => |tok| {
                const adopt = !refused or
                    (rejected.len > 0 and !std.mem.eql(u8, tok, rejected));
                if (adopt) {
                    codex.renew_ok = true;
                    return checked;
                }
            },
            .failure => {},
        }
    }

    const refreshed = try codex.query_app_server(scratch, true);
    switch (refreshed) {
        .token => {
            codex.renew_ok = true;
            return refreshed;
        },
        .failure => return refreshed,
    }
}

fn query_app_server(
    codex: *CodexLogin,
    scratch: Allocator,
    refresh_token: bool,
) Allocator.Error!Read {
    const exe = if (codex.exe.len > 0)
        codex.exe
    else
        try claude_login.which(scratch, codex.io, codex.path_env, "codex");
    if (exe.len == 0) return .{ .failure = .missing_cli };
    const argv = app_server_argv(exe);
    const result = codex.app_server_run.run_fn(
        codex.app_server_run.context,
        scratch,
        codex.io,
        &argv,
        codex.temp_dir,
        refresh_token,
    );
    return switch (result) {
        .output => |line| parse(scratch, line, chatgpt_login.now_s(codex.io)),
        .failed => .{ .failure = .unavailable },
    };
}

/// Fixed argv for `codex app-server` over stdio.
fn app_server_argv(exe: []const u8) [2][]const u8 {
    return .{ exe, "app-server" };
}

/// Starts `codex app-server` over stdio, sends `initialize` and `getAuthStatus`, and returns the
/// `getAuthStatus` response line. A test build refuses it and counts the refusal.
fn run_app_server(
    _: ?*anyopaque,
    scratch: Allocator,
    io: std.Io,
    argv: []const []const u8,
    cwd: []const u8,
    refresh_token: bool,
) RunResult {
    if (builtin.is_test) {
        _ = test_refused_runs.fetchAdd(1, .monotonic);
        return .failed;
    }
    var child = std.process.spawn(io, .{
        .argv = argv,
        .cwd = .{ .path = cwd },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
    }) catch return .failed;
    defer child.kill(io);

    var streams_buf: std.Io.File.MultiReader.Buffer(1) = undefined;
    var multi_reader: std.Io.File.MultiReader = undefined;
    multi_reader.init(scratch, io, streams_buf.toStreams(), &.{child.stdout.?});
    defer multi_reader.deinit();

    const timeout: std.Io.Timeout = .{ .duration = .{
        .raw = .fromMilliseconds(RUN_TIMEOUT_MS),
        .clock = .awake,
    } };
    const deadline = timeout.toDeadline(io);
    var scanned: usize = 0;

    const stdin = child.stdin.?;
    stdin.writeStreamingAll(io, INITIALIZE_LINE) catch return .failed;
    const init_line = read_response_line(
        scratch,
        &multi_reader,
        &scanned,
        1,
        deadline,
    ) orelse return .failed;
    if (!has_result_object(scratch, init_line)) return .failed;

    stdin.writeStreamingAll(io, INITIALIZED_LINE) catch return .failed;
    const auth_line = if (refresh_token) AUTH_STATUS_REFRESH_LINE else AUTH_STATUS_READ_LINE;
    stdin.writeStreamingAll(io, auth_line) catch return .failed;

    const response = read_response_line(
        scratch,
        &multi_reader,
        &scanned,
        2,
        deadline,
    ) orelse return .failed;
    return .{ .output = response };
}

fn read_response_line(
    scratch: Allocator,
    multi_reader: *std.Io.File.MultiReader,
    scanned: *usize,
    target_id: i64,
    deadline: std.Io.Timeout,
) ?[]const u8 {
    const reader = multi_reader.reader(0);
    var lines_seen: u32 = 0;
    for (0..LINES_MAX) |_| {
        const bytes = reader.buffered();
        while (std.mem.findScalarPos(u8, bytes, scanned.*, '\n')) |end| {
            if (lines_seen >= LINES_MAX) return null;
            lines_seen += 1;
            const line = std.mem.trim(u8, bytes[scanned.*..end], " \t\r");
            scanned.* = end + 1;
            if (line.len == 0) continue;
            if (matches_id(scratch, line, target_id)) {
                return scratch.dupe(u8, line) catch null;
            }
        }
        if (bytes.len >= OUTPUT_BYTES_MAX) return null;
        multi_reader.fill(READ_STEP_BYTES, deadline) catch return null;
    }
    return null;
}

fn matches_id(scratch: Allocator, line: []const u8, target_id: i64) bool {
    const doc = Document.parse(scratch, line) catch return false;
    if (doc.tag(.root) != .object) return false;
    const id_index = doc.find(.root, "id") orelse return false;
    return doc.tag(id_index) == .integer and doc.integer(id_index) == target_id;
}

fn has_result_object(scratch: Allocator, line: []const u8) bool {
    const doc = Document.parse(scratch, line) catch return false;
    if (doc.tag(.root) != .object) return false;
    if (doc.find(.root, "error") != null) return false;
    const result = doc.find(.root, "result") orelse return false;
    return doc.tag(result) == .object;
}

/// Parses one `getAuthStatus` JSON-RPC response line. `now` is Unix seconds.
/// A JWT that ends within `EARLY_S` (60 s) counts as expired; a token with no readable `exp`
/// stays valid until the provider refuses it.
pub fn parse(scratch: Allocator, line: []const u8, now: i64) Allocator.Error!Read {
    const doc = Document.parse(scratch, line) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .failure = .unavailable },
    };
    if (doc.tag(.root) != .object) return .{ .failure = .unavailable };
    if (doc.find(.root, "error") != null) return .{ .failure = .unavailable };
    const result = doc.find(.root, "result") orelse return .{ .failure = .unavailable };
    if (doc.tag(result) != .object) return .{ .failure = .unavailable };

    const method_index = doc.find(result, "authMethod") orelse return .{ .failure = .no_login };
    switch (doc.tag(method_index)) {
        .null => return .{ .failure = .no_login },
        .string => {},
        else => return .{ .failure = .unavailable },
    }
    const method = AUTH_METHODS.get(doc.string(method_index)) orelse
        return .{ .failure = .unavailable };
    switch (method) {
        .api_key => return .{ .failure = .api_key },
        .chatgpt, .chatgpt_auth_tokens => {},
    }

    const token_index = doc.find(result, "authToken") orelse return .{ .failure = .no_login };
    switch (doc.tag(token_index)) {
        .null => return .{ .failure = .no_login },
        .string => {},
        else => return .{ .failure = .unavailable },
    }
    const token = doc.string(token_index);
    if (token.len == 0) return .{ .failure = .no_login };
    if (!valid_token(token)) return .{ .failure = .unavailable };

    const exp = chatgpt_login.token_exp(token);
    if (exp > 0 and exp <= now +| EARLY_S) return .{ .failure = .expired };
    return .{ .token = token };
}

fn valid_token(token: []const u8) bool {
    for (token) |byte| {
        if (byte <= ' ' or byte == '"' or byte == '\\' or byte == 0x7f) return false;
    }
    return true;
}

fn copy(buffer: []u8, secret: []const u8) ?adapter.Credential {
    if (secret.len > buffer.len) return null;
    @memcpy(buffer[0..secret.len], secret);
    return .{ .secret = buffer[0..secret.len] };
}

/// A test build's refusal of an account effect: for the log only.
fn log_refusal(text: []const u8) void {
    std.log.warn("{s}", .{text});
}

const testing = std.testing;

fn make_jwt(scratch: Allocator, exp: i64) ![]const u8 {
    const header = "{\"alg\":\"none\",\"typ\":\"JWT\"}";
    const payload = try std.fmt.allocPrint(scratch, "{{\"exp\":{d}}}", .{exp});
    const encoder = std.base64.url_safe_no_pad.Encoder;
    const h = try scratch.alloc(u8, encoder.calcSize(header.len));
    _ = encoder.encode(h, header);
    const p = try scratch.alloc(u8, encoder.calcSize(payload.len));
    _ = encoder.encode(p, payload);
    return std.mem.concat(scratch, u8, &.{ h, ".", p, ".sig" });
}

fn auth_reply(scratch: Allocator, method: []const u8, token: []const u8) ![]const u8 {
    return std.fmt.allocPrint(
        scratch,
        "{{\"id\":2,\"result\":{{\"authMethod\":\"{s}\"," ++
            "\"authToken\":\"{s}\",\"requiresOpenaiAuth\":true}}}}",
        .{ method, token },
    );
}

fn expect_failure(expected: Failure, found: Read) !void {
    try testing.expectEqual(std.meta.Tag(Read).failure, std.meta.activeTag(found));
    try testing.expectEqual(expected, found.failure);
}

const FakeRun = struct {
    arena: Allocator,
    read_reply: []const u8,
    refresh_reply: []const u8,
    fail_refresh: bool = false,
    reads: u32 = 0,
    refreshes: u32 = 0,
    args: std.ArrayList(u8) = .empty,
    cwd: []const u8 = "",

    fn app_server_run(fake: *FakeRun) AppServerRun {
        return .{ .context = fake, .run_fn = run };
    }

    fn run(
        context: ?*anyopaque,
        _: Allocator,
        _: std.Io,
        argv: []const []const u8,
        cwd: []const u8,
        refresh_token: bool,
    ) RunResult {
        const fake: *FakeRun = @ptrCast(@alignCast(context.?));
        fake.args.clearRetainingCapacity();
        for (argv[1..]) |arg| {
            fake.args.appendSlice(fake.arena, arg) catch return .failed;
            fake.args.append(fake.arena, '|') catch return .failed;
        }
        fake.cwd = fake.arena.dupe(u8, cwd) catch return .failed;
        if (refresh_token) {
            fake.refreshes += 1;
            if (fake.fail_refresh) return .failed;
            fake.read_reply = fake.refresh_reply;
            return .{ .output = fake.refresh_reply };
        }
        fake.reads += 1;
        return .{ .output = fake.read_reply };
    }
};

const NoteLog = struct {
    arena: Allocator,
    levels: std.ArrayList(Login.Level) = .empty,
    texts: std.ArrayList([]const u8) = .empty,

    fn note(log: *NoteLog) Login.Note {
        return .{ .context = log, .note_fn = record };
    }

    fn record(context: ?*anyopaque, level: Login.Level, text: []const u8) void {
        const log: *NoteLog = @ptrCast(@alignCast(context.?));
        log.levels.append(log.arena, level) catch return;
        const duped = log.arena.dupe(u8, text) catch return;
        log.texts.append(log.arena, duped) catch return;
    }
};

fn fake_login(base: []const u8, fake: *FakeRun) CodexLogin {
    return .{
        .gpa = testing.allocator,
        .io = testing.io,
        .exe = "codex-fake",
        .app_server_run = fake.app_server_run(),
        .path_env = "",
        .temp_dir = base,
    };
}

fn unexpected_run(
    _: ?*anyopaque,
    _: Allocator,
    _: std.Io,
    _: []const []const u8,
    _: []const u8,
    _: bool,
) RunResult {
    @panic("unexpected codex app-server run");
}

test "codex login: a marked safe-root runner refuses account credential effects" {
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try env.put(safe_root.HARNESS_ENV, "not-a-pid");
    try env.put(TOKEN_ENV, "env-token");
    var codex: CodexLogin = .init(testing.allocator, testing.io, &env);
    codex.app_server_run = .{ .run_fn = unexpected_run };
    const found = try codex.credential(testing.allocator, .none);
    try expect_failure(.test_harness, found);
    try testing.expect(!codex.renew_login(true));
    try testing.expectEqual(@as(i64, 0), codex.renew_at_ms.load(.acquire));
}

test "codex login: the auth status gives its token; a signed-out answer fails with a text that holds no credential" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const now: i64 = 1_700_000_000;

    // Valid ChatGPT JWT with more than 60 s left.
    const jwt_ok = try make_jwt(arena, now + EARLY_S + 1);
    const ok_reply = try auth_reply(arena, "chatgpt", jwt_ok);
    try testing.expectEqualStrings(jwt_ok, (try parse(arena, ok_reply, now)).token);

    // Opaque token with no readable exp stays valid until refused; chatgptAuthTokens too.
    const opaque_reply = try auth_reply(arena, "chatgpt", "opaque-codex-token");
    try testing.expectEqualStrings(
        "opaque-codex-token",
        (try parse(arena, opaque_reply, now)).token,
    );
    const ext_reply = try auth_reply(arena, "chatgptAuthTokens", jwt_ok);
    try testing.expectEqualStrings(jwt_ok, (try parse(arena, ext_reply, now)).token);

    // Signed out: null authMethod, missing authMethod, null or empty authToken.
    const signed_out = "{\"id\":2,\"result\":{\"authMethod\":null," ++
        "\"authToken\":null,\"requiresOpenaiAuth\":true}}";
    try expect_failure(.no_login, try parse(arena, signed_out, now));
    const missing_method = "{\"id\":2,\"result\":{\"authToken\":\"secret-a\"}}";
    try expect_failure(.no_login, try parse(arena, missing_method, now));
    const empty_token = "{\"id\":2,\"result\":{\"authMethod\":\"chatgpt\",\"authToken\":\"\"}}";
    try expect_failure(.no_login, try parse(arena, empty_token, now));
    const null_token = "{\"id\":2,\"result\":{\"authMethod\":\"chatgpt\",\"authToken\":null}}";
    try expect_failure(.no_login, try parse(arena, null_token, now));
    try testing.expectEqualStrings(
        "No Codex login found; sign in with Codex (codex login)",
        Failure.no_login.text(),
    );

    // API key authMethod fails with the API key text.
    const api_key_lower = try auth_reply(arena, "apikey", "sk-secret-lower");
    try expect_failure(.api_key, try parse(arena, api_key_lower, now));
    const api_key_camel = try auth_reply(arena, "apiKey", "sk-secret-camel");
    try expect_failure(.api_key, try parse(arena, api_key_camel, now));
    try testing.expectEqualStrings(
        "The Codex login is an API key, not a ChatGPT login; " ++
            "sign in with Codex (codex login)",
        Failure.api_key.text(),
    );

    // Malformed JSON, RPC errors, unknown auth methods, and bad token bytes fail unavailable.
    try expect_failure(.unavailable, try parse(arena, "{\"id\":2", now));
    try expect_failure(.unavailable, try parse(arena, "[\"secret-b\"]", now));
    const rpc_err = "{\"id\":2,\"error\":{\"code\":-32000,\"message\":\"secret-c\"}}";
    try expect_failure(.unavailable, try parse(arena, rpc_err, now));
    const unknown_method = try auth_reply(arena, "headers", "secret-d");
    try expect_failure(.unavailable, try parse(arena, unknown_method, now));
    const bad_tokens = [_][]const u8{
        "{\"id\":2,\"result\":{\"authMethod\":\"chatgpt\",\"authToken\":\"secret e\"}}",
        "{\"id\":2,\"result\":{\"authMethod\":\"chatgpt\",\"authToken\":\"secret\\\"e\"}}",
        "{\"id\":2,\"result\":{\"authMethod\":\"chatgpt\",\"authToken\":\"secret\\\\e\"}}",
        "{\"id\":2,\"result\":{\"authMethod\":\"chatgpt\",\"authToken\":\"secret\\u007fe\"}}",
        "{\"id\":2,\"result\":{\"authMethod\":\"chatgpt\",\"authToken\":\"secret\\ne\"}}",
    };
    for (bad_tokens) |reply| try expect_failure(.unavailable, try parse(arena, reply, now));

    // Exact part 4 texts for unavailable and missing_cli, and zero credential bytes in any text.
    try testing.expectEqualStrings(
        "Codex CLI login is unavailable: sign in with Codex (codex login), " ++
            "or set YMIR_CODEX_ACCESS_TOKEN in Settings → Providers",
        Failure.unavailable.text(),
    );
    try testing.expectEqualStrings(
        "Codex CLI was not found: install Codex, or set " ++
            "YMIR_CODEX_ACCESS_TOKEN in Settings → Providers",
        Failure.missing_cli.text(),
    );
    for (std.enums.values(Failure)) |failure| {
        try testing.expect(std.mem.find(u8, failure.text(), "secret") == null);
    }

    // Source order: YMIR_CODEX_ACCESS_TOKEN wins over codex and is never renewed.
    var env_with_token: std.process.Environ.Map = .init(testing.allocator);
    defer env_with_token.deinit();
    try env_with_token.put(TOKEN_ENV, "user-env-token");
    var env_codex: CodexLogin = .init(testing.allocator, testing.io, &env_with_token);
    env_codex.app_server_run = .{ .run_fn = unexpected_run };
    try testing.expectEqualStrings("user-env-token", (try env_codex.read(arena)).token);
    try testing.expect(!env_codex.renew_login(true));

    // Missing CLI on empty PATH fails with missing_cli.
    var empty_env: std.process.Environ.Map = .init(testing.allocator);
    defer empty_env.deinit();
    var missing: CodexLogin = .init(testing.allocator, testing.io, &empty_env);
    missing.app_server_run = .{ .run_fn = unexpected_run };
    try expect_failure(.missing_cli, try missing.read(arena));
}

test "codex login: a token near its end asks codex to renew it once; a renewal waits its gap" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);

    // Exactly 60 s left counts as expired.
    const now = chatgpt_login.now_s(io);
    const soon = try make_jwt(arena, now + EARLY_S);
    const fresh = try make_jwt(arena, now + 3600);
    const soon_reply = try auth_reply(arena, "chatgpt", soon);
    const fresh_reply = try auth_reply(arena, "chatgpt", fresh);
    try expect_failure(.expired, try parse(arena, soon_reply, now));

    var fake: FakeRun = .{
        .arena = arena,
        .read_reply = soon_reply,
        .refresh_reply = fresh_reply,
    };
    var codex = fake_login(base, &fake);
    var notes: NoteLog = .{ .arena = arena };

    // prepare sees expiring token, sends EXPIRED_NOTE, renews once under the writer lock.
    const login_value = codex.login();
    var buffer: [adapter.CREDENTIAL_BYTES_MAX]u8 = undefined;
    const link: transport.Link = undefined;
    const prepared = login_value.prepare(link, .{}, &buffer, notes.note());
    try testing.expect(prepared.failure == null);
    try testing.expect(prepared.renewed);
    try testing.expectEqualStrings(fresh, prepared.credential.secret);
    try testing.expectEqual(@as(u32, 1), fake.reads);
    try testing.expectEqual(@as(u32, 1), fake.refreshes);
    try testing.expectEqualStrings("app-server|", fake.args.items);
    try testing.expectEqualStrings(base, fake.cwd);
    try testing.expectEqual(@as(usize, 1), notes.texts.items.len);
    try testing.expectEqual(Login.Level.info, notes.levels.items[0]);
    try testing.expectEqualStrings(EXPIRED_NOTE, notes.texts.items[0]);

    // Cross-process writer lock file was created in temp_dir.
    const lock_file = try std.fs.path.join(arena, &.{ base, LOCK_NAME ++ ".writer-lock" });
    _ = try std.Io.Dir.cwd().statFile(io, lock_file, .{});

    // A second renewal within the 5-minute gap does not run codex again.
    try testing.expect(!codex.renew_login(true));
    try testing.expectEqual(@as(u32, 1), fake.refreshes);

    // A valid login needs no refresh unless refused; a 401 renewal returns the fresh token.
    const newer = try make_jwt(arena, now + 7200);
    const newer_reply = try auth_reply(arena, "chatgpt", newer);
    var fake_401: FakeRun = .{
        .arena = arena,
        .read_reply = fresh_reply,
        .refresh_reply = newer_reply,
    };
    var codex_401 = fake_login(base, &fake_401);
    try testing.expect(codex_401.renew_login(false));
    try testing.expectEqual(@as(u32, 0), fake_401.refreshes);
    var ok_notes: NoteLog = .{ .arena = arena };
    const renewed_cred = codex_401.login().renew(
        link,
        .{ .secret = fresh },
        &buffer,
        ok_notes.note(),
    );
    try testing.expectEqualStrings(newer, renewed_cred.?.secret);
    try testing.expectEqual(@as(u32, 1), fake_401.refreshes);
    try testing.expectEqual(@as(usize, 1), ok_notes.texts.items.len);
    try testing.expectEqualStrings(REFUSED_NOTE, ok_notes.texts.items[0]);

    // Refused after a 401 when refresh fails: sends REFUSED_NOTE, then RENEW_FAILED.
    var fake_fail: FakeRun = .{
        .arena = arena,
        .read_reply = fresh_reply,
        .refresh_reply = fresh_reply,
        .fail_refresh = true,
    };
    var codex_fail = fake_login(base, &fake_fail);
    var fail_notes: NoteLog = .{ .arena = arena };
    const failed_cred = codex_fail.login().renew(
        link,
        .{ .secret = fresh },
        &buffer,
        fail_notes.note(),
    );
    try testing.expect(failed_cred == null);
    try testing.expectEqual(@as(u32, 1), fake_fail.refreshes);
    try testing.expectEqual(@as(usize, 2), fail_notes.texts.items.len);
    try testing.expectEqual(Login.Level.info, fail_notes.levels.items[0]);
    try testing.expectEqualStrings(REFUSED_NOTE, fail_notes.texts.items[0]);
    try testing.expectEqual(Login.Level.@"error", fail_notes.levels.items[1]);
    try testing.expectEqualStrings(RENEW_FAILED, fail_notes.texts.items[1]);
}

test "codex login: a test build never starts codex" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);

    var environ: std.process.Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    try environ.put("TMPDIR", base);
    try environ.put("PATH", base);

    const marker = try std.fs.path.join(arena, &.{ base, "codex-started" });
    const script = try std.fmt.allocPrint(
        arena,
        "#!/bin/sh\ntouch '{s}'\nexit 0\n",
        .{marker},
    );
    const codex_exe = try std.fs.path.join(arena, &.{ base, "codex" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = codex_exe, .data = script });

    var codex: CodexLogin = .init(testing.allocator, io, &environ);
    const runs = test_refused_runs.load(.monotonic);
    try expect_failure(.unavailable, try codex.read(arena));
    try testing.expectEqual(runs + 1, test_refused_runs.load(.monotonic));
    try testing.expect(!codex.renew_login(true));
    try testing.expectEqual(runs + 2, test_refused_runs.load(.monotonic));
    try testing.expectError(
        error.FileNotFound,
        std.Io.Dir.cwd().statFile(io, marker, .{}),
    );
}
