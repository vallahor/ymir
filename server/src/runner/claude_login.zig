//! The Claude subscription login (provider `claude-subscription`): Claude Code's own login,
//! read only. ymir never refreshes the token itself (two refreshers would invalidate each
//! other): a short `claude -p` run renews it, and the login is read again. The login comes
//! from `$CLAUDE_CONFIG_DIR/.credentials.json`, else the Keychain item
//! "Claude Code-credentials" (macOS), else `~/.claude/.credentials.json`. One renewal runs at
//! a time across the processes that share the login: it holds the writer lock
//! `<temp>/ymir-claude-login.lock`.

const ClaudeLogin = @This();

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const Document = @import("../wire/document.zig");
const WriterLock = @import("../session/lock.zig").WriterLock;
const transport = @import("../providers/transport.zig");
const Login = @import("../agent/login.zig");
const adapter = @import("../providers/adapter.zig");
const safe_root = @import("safe_root");

const Allocator = std.mem.Allocator;

pub const PROVIDER = "claude-subscription";
/// A token of the user's own: it wins over the login and is never renewed.
pub const TOKEN_ENV = "YMIR_CLAUDE_ACCESS_TOKEN";
pub const CONFIG_DIR_ENV = "CLAUDE_CONFIG_DIR";
/// Another program than `claude` on PATH renews the login (tests).
pub const EXE_ENV = "YMIR_CLAUDE_EXE";
pub const SERVICE = "Claude Code-credentials";
pub const LOCK_NAME = "ymir-claude-login.lock";

/// A login that ends this soon counts as expired: it must not end during a request.
pub const EARLY_MS: i64 = 60_000;
/// One renewal at most this often: a renewal that did not help is not tried again at once.
pub const RENEW_GAP_MS: i64 = 5 * 60_000;
/// The longest wait for another process's renewal.
pub const RENEW_WAIT_MS: u32 = 60_000;
pub const LOCK_TRY_MS: u32 = 100;
/// The longest renewal run and Keychain read.
pub const RUN_TIMEOUT_MS: u32 = 120_000;
pub const CREDENTIALS_BYTES_MAX: u32 = 64 << 10;
pub const OUTPUT_BYTES_MAX: u32 = 64 << 10;
pub const PATH_DIRS_MAX: u32 = 256;

pub const EXPIRED_NOTE = "The Claude Code login expired: asking Claude Code to renew it…";
pub const REFUSED_NOTE = "The Claude Code login was refused: asking Claude Code to renew it…";
pub const RENEW_FAILED = "Claude Code login renewal failed";

/// Why the login gives no token. No text holds credential bytes.
pub const Failure = enum {
    unavailable,
    test_harness,
    invalid,
    no_login,
    no_token,
    token_invalid,
    expiry_invalid,
    expired,

    pub fn text(failure: Failure) []const u8 {
        return switch (failure) {
            .unavailable => "Claude Code login is unavailable: sign in with Claude Code, or " ++
                "set YMIR_CLAUDE_ACCESS_TOKEN in Settings → Providers",
            .test_harness => safe_root.describe(error.HarnessAccountEffect),
            .invalid => "Claude Code credentials are invalid; sign in again with Claude Code",
            .no_login => "No Claude subscription login found; sign in with Claude Code",
            .no_token => "No Claude subscription access token found; sign in with Claude Code",
            .token_invalid => "Claude Code access token is invalid; sign in again with Claude Code",
            .expiry_invalid => "Claude Code login expiry is invalid; " ++
                "sign in again with Claude Code",
            .expired => "Claude Code login has expired: open Claude Code to renew it, " ++
                "then retry in ymir",
        };
    }
};

/// The token (in the caller's scratch memory), or why there is none.
pub const Read = union(enum) {
    token: []const u8,
    failure: Failure,
};

pub const ReadError = error{
    /// A test build asked for the real OS Keychain without injecting a fake reader.
    RealKeychainInTest,
} || Allocator.Error;

/// A generic password by its service name; empty when there is none or it is not allowed.
pub const SecretRead = *const fn (
    scratch: Allocator,
    io: std.Io,
    service: []const u8,
) ReadError![]const u8;

/// The renewal command: runs `argv` in folder `cwd`; true when it ended with success.
pub const RenewRun = struct {
    context: ?*anyopaque = null,
    run_fn: *const fn (
        context: ?*anyopaque,
        scratch: Allocator,
        io: std.Io,
        argv: []const []const u8,
        cwd: []const u8,
    ) bool,
};

/// The system Keychain reads and renewal runs that a test build refused: a test never reads
/// the user's Keychain and never starts `claude` (a paid call). Each test gives its fakes.
pub var test_refused_reads: std.atomic.Value(u32) = .init(0);
pub var test_refused_runs: std.atomic.Value(u32) = .init(0);

/// Where the login is read.
pub const Source = struct {
    /// `$CLAUDE_CONFIG_DIR`; empty: the Keychain, then `<home>/.claude`.
    config_dir: []const u8,
    home: []const u8,
    secret_read: SecretRead,
};

gpa: Allocator,
io: std.Io,
source: Source,
/// `$YMIR_CLAUDE_EXE`; empty: `claude` on PATH.
exe: []const u8,
renew_run: RenewRun = .{ .run_fn = run_command },
path_env: []const u8,
/// The renewal's working folder and the folder of its lock.
temp_dir: []const u8,
account_effect_allowed: bool = true,
/// One renewal at a time: the agents of one process share the login.
mutex: std.Io.Mutex = .init,
/// Milliseconds of the last renewal; 0: none.
renew_at_ms: std.atomic.Value(i64) = .init(0),
/// The last renewal's result (under `mutex`).
renew_ok: bool = false,

/// The strings stay views of `environ`, which outlives the login.
pub fn init(gpa: Allocator, io: std.Io, environ: *const std.process.Environ.Map) ClaudeLogin {
    const home_env = if (builtin.os.tag == .windows) "USERPROFILE" else "HOME";
    const temp_env = if (builtin.os.tag == .windows) "TEMP" else "TMPDIR";
    const temp = environ.get(temp_env) orelse "";
    const account_effect_allowed = if (safe_root.check_account_effect(environ)) |_|
        true
    else |_|
        false;
    return .{
        .gpa = gpa,
        .io = io,
        .source = .{
            .config_dir = environ.get(CONFIG_DIR_ENV) orelse "",
            .home = environ.get(home_env) orelse "",
            .secret_read = keychain_read,
        },
        .exe = environ.get(EXE_ENV) orelse "",
        .path_env = environ.get("PATH") orelse "",
        .temp_dir = if (temp.len > 0) temp else "/tmp",
        .account_effect_allowed = account_effect_allowed,
    };
}

/// The login of the agent's requests. The caller gives it only where no token of the user's
/// own (`TOKEN_ENV`) is set.
pub fn login(claude: *ClaudeLogin) Login {
    return .{ .context = claude, .prepare_fn = prepare, .renew_fn = renew };
}

fn prepare(
    context: *anyopaque,
    link: transport.Link,
    current: adapter.Credential,
    buffer: []u8,
    note: Login.Note,
) Login.Prepared {
    _ = link;
    const claude: *ClaudeLogin = @ptrCast(@alignCast(context));
    var arena: std.heap.ArenaAllocator = .init(claude.gpa);
    defer arena.deinit();
    const found = claude.credential(arena.allocator(), note) catch |err| switch (err) {
        error.OutOfMemory => return .{ .credential = current, .failure = "out of memory" },
        error.RealKeychainInTest => return .{
            .credential = current,
            .failure = "real OS keychain refused in test build",
        },
    };
    switch (found) {
        .token => |token| {
            const fresh = copy(buffer, token) orelse return .{
                .credential = current,
                .failure = Failure.token_invalid.text(),
            };
            return .{ .credential = fresh };
        },
        .failure => |failure| return .{ .credential = current, .failure = failure.text() },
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
    _ = rejected;
    const claude: *ClaudeLogin = @ptrCast(@alignCast(context));
    note.send(.info, REFUSED_NOTE);
    if (!claude.renew_login(true)) {
        note.send(.@"error", RENEW_FAILED);
        return null;
    }
    var arena: std.heap.ArenaAllocator = .init(claude.gpa);
    defer arena.deinit();
    const found = claude.credential(arena.allocator(), note) catch |err| switch (err) {
        error.OutOfMemory, error.RealKeychainInTest => return null,
    };
    switch (found) {
        .token => |token| return copy(buffer, token),
        .failure => |failure| {
            note.send(.@"error", failure.text());
            return null;
        },
    }
}

/// The login's token; an expired login is renewed once first, with a note for the user.
pub fn credential(
    claude: *ClaudeLogin,
    scratch: Allocator,
    note: Login.Note,
) ReadError!Read {
    const first = try claude.read(scratch);
    switch (first) {
        .token => return first,
        .failure => |failure| if (failure != .expired) return first,
    }
    note.send(.info, EXPIRED_NOTE);
    if (!claude.renew_login(false)) return first;
    return claude.read(scratch);
}

pub fn read(claude: *ClaudeLogin, scratch: Allocator) ReadError!Read {
    if (!claude.account_effect_allowed) return .{ .failure = .test_harness };
    return read_from(scratch, claude.io, claude.source, now_ms(claude.io));
}

fn valid(claude: *ClaudeLogin) bool {
    var arena: std.heap.ArenaAllocator = .init(claude.gpa);
    defer arena.deinit();
    const result = claude.read(arena.allocator()) catch return false;
    return result == .token;
}

/// Asks Claude Code to renew its login: a minimal run of `claude -p` on haiku renews the token
/// before its request. True when the login may be read again: renewed here, by another agent
/// while this one waited, or (`refused` false: the login only expired) by Claude Code itself.
/// `refused`: the provider refused a token that had not expired yet. Blocks for seconds.
pub fn renew_login(claude: *ClaudeLogin, refused: bool) bool {
    if (!claude.account_effect_allowed) {
        log_refusal(Failure.test_harness.text());
        return false;
    }
    const io = claude.io;
    const seen = claude.renew_at_ms.load(.acquire);
    claude.mutex.lockUncancelable(io);
    defer claude.mutex.unlock(io);
    // Subagents that meet the same login wait here; the first one's renewal answers them.
    if (claude.renew_at_ms.load(.acquire) != seen) return claude.renew_ok;
    if (!refused and claude.valid()) return true;
    const now = now_ms(io);
    if (seen != 0 and now - seen < RENEW_GAP_MS) return false;
    claude.renew_at_ms.store(now, .release);
    claude.renew_ok = false;

    var arena_state: std.heap.ArenaAllocator = .init(claude.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Refused: a waiter that then finds another token takes the other process's renewal.
    const rejected: []const u8 = switch (claude.read(arena) catch return false) {
        .token => |token| token,
        .failure => "",
    };
    const temp = std.mem.trimEnd(u8, claude.temp_dir, "/");
    const lock_path = std.mem.concat(arena, u8, &.{ temp, "/", LOCK_NAME }) catch return false;
    // Other processes renew the same login: one `claude -p` at a time, since two refreshes
    // with one refresh token make the second fail.
    var lock: ?WriterLock = null;
    defer if (lock) |*held| held.release();
    var tries: u32 = 0;
    while (tries < RENEW_WAIT_MS / LOCK_TRY_MS) : (tries += 1) {
        if (WriterLock.acquire(claude.gpa, io, lock_path)) |taken| {
            lock = taken;
            break;
        } else |err| switch (err) {
            error.Busy, error.OutOfMemory => {},
        }
        if (!refused and claude.valid()) return claude.settle(true);
        io.sleep(.fromMilliseconds(LOCK_TRY_MS), .awake) catch |err| switch (err) {
            error.Canceled => return false,
        };
    }
    if (!refused and claude.valid()) return claude.settle(true);
    if (refused) {
        switch (claude.read(arena) catch return false) {
            .token => |token| if (!std.mem.eql(u8, token, rejected)) return claude.settle(true),
            .failure => {},
        }
    }
    const exe = if (claude.exe.len > 0)
        claude.exe
    else
        which(arena, io, claude.path_env, "claude") catch return false;
    if (exe.len == 0) return false;
    const ran = claude.renew_run.run_fn(
        claude.renew_run.context,
        arena,
        io,
        &renewal_argv(exe),
        claude.temp_dir,
    );
    // A failed run may still find the login renewed by another process meanwhile.
    return claude.settle(ran or (!refused and claude.valid()));
}

fn settle(claude: *ClaudeLogin, ok: bool) bool {
    claude.renew_ok = ok;
    return ok;
}

/// A minimal `claude -p` run on haiku: it renews the login before its request.
fn renewal_argv(exe: []const u8) [8][]const u8 {
    return .{
        exe,
        "-p",
        "--model",
        "haiku",
        "--no-session-persistence",
        "--tools",
        "",
        "Reply with OK.",
    };
}

/// The system run of the renewal. A test build refuses it and counts the refusal.
fn run_command(
    _: ?*anyopaque,
    scratch: Allocator,
    io: std.Io,
    argv: []const []const u8,
    cwd: []const u8,
) bool {
    if (builtin.is_test) {
        _ = test_refused_runs.fetchAdd(1, .monotonic);
        return false;
    }
    const timeout: std.Io.Timeout = .{ .duration = .{
        .raw = .fromMilliseconds(RUN_TIMEOUT_MS),
        .clock = .awake,
    } };
    const result = std.process.run(scratch, io, .{
        .argv = argv,
        .cwd = .{ .path = cwd },
        .stdout_limit = .limited(OUTPUT_BYTES_MAX),
        .stderr_limit = .limited(OUTPUT_BYTES_MAX),
        .timeout = timeout.toDeadline(io),
    }) catch return false;
    return result.term.eql(.success);
}

/// Reads the login from `source`. A nonempty Keychain secret decides, also when it is
/// malformed or expired: no file is read then.
pub fn read_from(scratch: Allocator, io: std.Io, source: Source, now: i64) ReadError!Read {
    var folder = source.config_dir;
    if (folder.len == 0) {
        const credentials = try source.secret_read(scratch, io, SERVICE);
        if (credentials.len > 0) return parse(scratch, credentials, now);
        folder = try std.fs.path.join(scratch, &.{ source.home, ".claude" });
    }
    const path = try std.fs.path.join(scratch, &.{ folder, ".credentials.json" });
    const limit: std.Io.Limit = .limited(CREDENTIALS_BYTES_MAX);
    const data = std.Io.Dir.cwd().readFileAlloc(io, path, scratch, limit) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .failure = .unavailable },
    };
    return parse(scratch, data, now);
}

/// The access token and its expiry only: the refresh token is never read. `now` and
/// `expiresAt` are Unix milliseconds.
pub fn parse(scratch: Allocator, credentials: []const u8, now: i64) Allocator.Error!Read {
    const doc = Document.parse(scratch, credentials) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .failure = .invalid },
    };
    if (doc.tag(.root) != .object) return .{ .failure = .invalid };
    const oauth = doc.find(.root, "claudeAiOauth") orelse return .{ .failure = .no_login };
    if (doc.tag(oauth) != .object) return .{ .failure = .no_login };
    const token_index = doc.find(oauth, "accessToken");
    const token = if (token_index) |index|
        (if (doc.tag(index) == .string) doc.string(index) else "")
    else
        "";
    if (token.len == 0) return .{ .failure = .no_token };
    for (token) |byte| {
        if (byte <= ' ' or byte == '"' or byte == '\\' or byte == 0x7f) {
            return .{ .failure = .token_invalid };
        }
    }
    if (doc.find(oauth, "expiresAt")) |expiry| {
        if (doc.tag(expiry) != .integer) return .{ .failure = .expiry_invalid };
        if (doc.integer(expiry) <= now +| EARLY_MS) return .{ .failure = .expired };
    }
    return .{ .token = token };
}

/// The Keychain item on macOS (`security find-generic-password -s NAME -w`); elsewhere none:
/// Claude Code keeps its file there. A test build refuses the real read with a named error.
fn keychain_read(scratch: Allocator, io: std.Io, service: []const u8) ReadError![]const u8 {
    if (builtin.is_test) {
        _ = test_refused_reads.fetchAdd(1, .monotonic);
        return error.RealKeychainInTest;
    }
    if (builtin.os.tag != .macos) return "";
    const timeout: std.Io.Timeout = .{ .duration = .{
        .raw = .fromMilliseconds(RUN_TIMEOUT_MS),
        .clock = .awake,
    } };
    const result = std.process.run(scratch, io, .{
        .argv = &.{ "security", "find-generic-password", "-s", service, "-w" },
        .stdout_limit = .limited(CREDENTIALS_BYTES_MAX),
        .stderr_limit = .limited(OUTPUT_BYTES_MAX),
        .timeout = timeout.toDeadline(io),
    }) catch return "";
    if (!result.term.eql(.success)) return "";
    return std.mem.trim(u8, result.stdout, " \t\r\n");
}

/// The file of command `name` on `path_env`; empty: none.
pub fn which(
    scratch: Allocator,
    io: std.Io,
    path_env: []const u8,
    name: []const u8,
) Allocator.Error![]const u8 {
    const windows = builtin.os.tag == .windows;
    const separator: u8 = if (windows) ';' else ':';
    const extensions: []const []const u8 = if (windows)
        &.{ ".exe", ".cmd", ".bat", "" }
    else
        &.{""};
    var folders = std.mem.splitScalar(u8, path_env, separator);
    var count: u32 = 0;
    while (folders.next()) |folder| : (count += 1) {
        if (count >= PATH_DIRS_MAX) break;
        if (folder.len == 0) continue;
        for (extensions) |extension| {
            const candidate = try std.mem.concat(scratch, u8, &.{ folder, "/", name, extension });
            const stat = std.Io.Dir.cwd().statFile(io, candidate, .{}) catch continue;
            if (stat.kind == .file) return candidate;
        }
    }
    return "";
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

pub fn now_ms(io: std.Io) i64 {
    const nanoseconds = std.Io.Timestamp.now(io, .real).nanoseconds;
    return @intCast(@divFloor(nanoseconds, std.time.ns_per_ms));
}

const testing = std.testing;

fn unexpected_secret(_: Allocator, _: std.Io, _: []const u8) ReadError![]const u8 {
    @panic("a test harness must not call the Keychain reader");
}

test "safe-root: a marked runner refuses both Claude account credential effects" {
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try env.put(safe_root.HARNESS_ENV, "not-a-pid");
    var claude: ClaudeLogin = .init(testing.allocator, testing.io, &env);
    claude.source.secret_read = unexpected_secret;
    const credential_found = try claude.credential(testing.allocator, .none);
    try testing.expectEqual(Failure.test_harness, credential_found.failure);
    try testing.expect(!claude.renew_login(true));
    try testing.expectEqual(0, claude.renew_at_ms.load(.acquire));
}

const FUTURE = "{\"claudeAiOauth\":{\"accessToken\":\"file-token\",\"expiresAt\":99999999999999}}";
const PAST = "{\"claudeAiOauth\":{\"accessToken\":\"old-token\",\"expiresAt\":1}}";

fn parsed(arena: Allocator, text: []const u8, now: i64) !Read {
    return parse(arena, text, now);
}

fn expect_failure(expected: Failure, found: Read) !void {
    try testing.expectEqual(std.meta.Tag(Read).failure, std.meta.activeTag(found));
    try testing.expectEqual(expected, found.failure);
}

test "claude login: a valid login gives its token; a token near its end counts as expired" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const now: i64 = 1_000_000;
    const no_expiry = "{\"claudeAiOauth\":{\"accessToken\":\"sk-ant-oat01-x\"}}";
    try testing.expectEqualStrings("sk-ant-oat01-x", (try parsed(arena, no_expiry, now)).token);
    const later = "{\"claudeAiOauth\":{\"accessToken\":\"t\",\"expiresAt\":1060001}}";
    try testing.expectEqualStrings("t", (try parsed(arena, later, now)).token);
    // Exactly a minute left, or less: expired.
    const minute = "{\"claudeAiOauth\":{\"accessToken\":\"t\",\"expiresAt\":1060000}}";
    try expect_failure(.expired, try parsed(arena, minute, now));
    try expect_failure(.expired, try parsed(arena, PAST, now));
    try testing.expectEqualStrings(
        "Claude Code login has expired: open Claude Code to renew it, then retry in ymir",
        Failure.expired.text(),
    );
}

test "claude login: malformed credentials fail with a text that holds no credential" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const now: i64 = 0;
    try expect_failure(.invalid, try parsed(arena, "{\"claudeAiOauth\":", now));
    try expect_failure(.invalid, try parsed(arena, "[\"secret-a\"]", now));
    try expect_failure(.no_login, try parsed(arena, "{\"other\":{}}", now));
    try expect_failure(.no_login, try parsed(arena, "{\"claudeAiOauth\":\"secret-b\"}", now));
    try expect_failure(.no_token, try parsed(arena, "{\"claudeAiOauth\":{}}", now));
    const number = "{\"claudeAiOauth\":{\"accessToken\":7}}";
    try expect_failure(.no_token, try parsed(arena, number, now));
    const empty = "{\"claudeAiOauth\":{\"accessToken\":\"\"}}";
    try expect_failure(.no_token, try parsed(arena, empty, now));
    const bad_tokens = [_][]const u8{
        "{\"claudeAiOauth\":{\"accessToken\":\"secret c\"}}",
        "{\"claudeAiOauth\":{\"accessToken\":\"secret\\\"c\"}}",
        "{\"claudeAiOauth\":{\"accessToken\":\"secret\\\\c\"}}",
        "{\"claudeAiOauth\":{\"accessToken\":\"secret\\u007fc\"}}",
        "{\"claudeAiOauth\":{\"accessToken\":\"secret\\nc\"}}",
    };
    for (bad_tokens) |text| try expect_failure(.token_invalid, try parsed(arena, text, now));
    const float = "{\"claudeAiOauth\":{\"accessToken\":\"t\",\"expiresAt\":1.5e15}}";
    try expect_failure(.expiry_invalid, try parsed(arena, float, now));
    const text = "{\"claudeAiOauth\":{\"accessToken\":\"t\",\"expiresAt\":\"99999999999999\"}}";
    try expect_failure(.expiry_invalid, try parsed(arena, text, now));
    for (std.enums.values(Failure)) |failure| {
        try testing.expect(std.mem.find(u8, failure.text(), "secret") == null);
    }
}

fn no_secret(_: Allocator, _: std.Io, _: []const u8) ReadError![]const u8 {
    return "";
}

fn keychain_secret(_: Allocator, _: std.Io, service: []const u8) ReadError![]const u8 {
    if (!std.mem.eql(u8, service, SERVICE)) return "";
    return "{\"claudeAiOauth\":{\"accessToken\":\"keychain-token\",\"expiresAt\":99999999999999}}";
}

fn malformed_secret(_: Allocator, _: std.Io, _: []const u8) ReadError![]const u8 {
    return "not json";
}

/// `<base>/<folder>/.credentials.json` with `text`; the folder's absolute path.
fn credentials_in(arena: Allocator, base: []const u8, folder: []const u8, text: []const u8) ![]u8 {
    const io = testing.io;
    const path = try std.fs.path.join(arena, &.{ base, folder });
    try std.Io.Dir.cwd().createDirPath(io, path);
    const file = try std.fs.path.join(arena, &.{ path, ".credentials.json" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = file, .data = text });
    return path;
}

test "claude login: the config folder wins, then a nonempty Keychain secret, then the home file" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const config = try credentials_in(arena, base, "config", FUTURE);
    const home = try std.fs.path.join(arena, &.{ base, "home" });
    const home_login = "{\"claudeAiOauth\":{\"accessToken\":\"home-token\"}}";
    _ = try credentials_in(arena, home, ".claude", home_login);
    const now: i64 = 0;
    // The config folder: its file, never the Keychain.
    const configured = try read_from(arena, io, .{
        .config_dir = config,
        .home = home,
        .secret_read = keychain_secret,
    }, now);
    try testing.expectEqualStrings("file-token", configured.token);
    // No config folder: the Keychain decides, also when its secret is malformed.
    const keychain = try read_from(arena, io, .{
        .config_dir = "",
        .home = home,
        .secret_read = keychain_secret,
    }, now);
    try testing.expectEqualStrings("keychain-token", keychain.token);
    try expect_failure(.invalid, try read_from(arena, io, .{
        .config_dir = "",
        .home = home,
        .secret_read = malformed_secret,
    }, now));
    // No Keychain secret: the home file.
    const home_read = try read_from(arena, io, .{
        .config_dir = "",
        .home = home,
        .secret_read = no_secret,
    }, now);
    try testing.expectEqualStrings("home-token", home_read.token);
    // No file: unavailable.
    const missing = try std.fs.path.join(arena, &.{ base, "missing" });
    try expect_failure(.unavailable, try read_from(arena, io, .{
        .config_dir = missing,
        .home = home,
        .secret_read = keychain_secret,
    }, now));
    try testing.expectEqualStrings("Claude Code login is unavailable: sign in with Claude Code, " ++
        "or set YMIR_CLAUDE_ACCESS_TOKEN in Settings → Providers", Failure.unavailable.text());
}

/// The renewal run of a test: it writes `fresh` as the login of `config`, keeps its arguments
/// and folder, and succeeds unless `code` is not 0. No process starts.
const FakeRun = struct {
    config: []const u8,
    fresh: []const u8,
    code: u8 = 0,
    runs: u32 = 0,
    /// The last run's arguments after the program, each followed by `|`.
    args: std.ArrayList(u8) = .empty,
    cwd: []const u8 = "",
    arena: Allocator,

    fn renew_run(fake: *FakeRun) RenewRun {
        return .{ .context = fake, .run_fn = run };
    }

    fn run(
        context: ?*anyopaque,
        _: Allocator,
        io: std.Io,
        argv: []const []const u8,
        cwd: []const u8,
    ) bool {
        const fake: *FakeRun = @ptrCast(@alignCast(context.?));
        fake.runs += 1;
        fake.args.clearRetainingCapacity();
        for (argv[1..]) |arg| {
            fake.args.appendSlice(fake.arena, arg) catch return false;
            fake.args.append(fake.arena, '|') catch return false;
        }
        fake.cwd = fake.arena.dupe(u8, cwd) catch return false;
        const file = std.fs.path.join(fake.arena, &.{ fake.config, ".credentials.json" }) catch
            return false;
        std.Io.Dir.cwd().writeFile(io, .{ .sub_path = file, .data = fake.fresh }) catch
            return false;
        return fake.code == 0;
    }
};

/// A login of `base/config` whose renewal is `fake`'s run.
fn fake_login(base: []const u8, fake: *FakeRun) ClaudeLogin {
    return .{
        .gpa = testing.allocator,
        .io = testing.io,
        .source = .{ .config_dir = fake.config, .home = base, .secret_read = no_secret },
        .exe = "claude-fake",
        .renew_run = fake.renew_run(),
        .path_env = "",
        .temp_dir = base,
    };
}

fn fake_run(arena: Allocator, base: []const u8, fresh: []const u8, code: u8) !FakeRun {
    const config = try std.fs.path.join(arena, &.{ base, "config" });
    return .{ .config = config, .fresh = fresh, .code = code, .arena = arena };
}

test "claude login: an expired login runs claude -p in the temp folder, then reads the new one" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    _ = try credentials_in(arena, base, "config", PAST);
    var fake = try fake_run(arena, base, FUTURE, 0);
    var claude = fake_login(base, &fake);
    const found = try claude.credential(arena, .none);
    try testing.expectEqualStrings("file-token", found.token);
    // The arguments, then the working folder: the temp folder.
    try testing.expectEqual(@as(u32, 1), fake.runs);
    const argv_text = "-p|--model|haiku|--no-session-persistence|--tools||Reply with OK.|";
    try testing.expectEqualStrings(argv_text, fake.args.items);
    try testing.expectEqualStrings(base, fake.cwd);
    // The lock is the reference's writer lock of `<temp>/ymir-claude-login.lock`.
    const lock_file = try std.fs.path.join(arena, &.{ base, LOCK_NAME ++ ".writer-lock" });
    _ = try std.Io.Dir.cwd().statFile(io, lock_file, .{});
}

test "claude login: a valid login is not renewed unless refused; a renewal waits its gap" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    _ = try credentials_in(arena, base, "config", FUTURE);
    const renewed = "{\"claudeAiOauth\":{\"accessToken\":\"renewed-token\"}}";
    var fake = try fake_run(arena, base, renewed, 0);
    var claude = fake_login(base, &fake);
    // Expired only: a valid login needs no run.
    try testing.expect(claude.renew_login(false));
    try testing.expectEqual(@as(u32, 0), fake.runs);
    // Refused: the run renews the login.
    try testing.expect(claude.renew_login(true));
    try testing.expectEqual(@as(u32, 1), fake.runs);
    try testing.expectEqualStrings("renewed-token", (try claude.read(arena)).token);
    // A second refusal within the gap gets no run.
    try testing.expect(!claude.renew_login(true));
    try testing.expectEqual(@as(u32, 1), fake.runs);
}

test "claude login: a failed run is a failed renewal; a missing login fails before a send" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var fake = try fake_run(arena, base, "{}", 1);
    var claude = fake_login(base, &fake);
    // No credentials file yet: the prepare step fails with the reference's text.
    const login_value = claude.login();
    var buffer: [adapter.CREDENTIAL_BYTES_MAX]u8 = undefined;
    const link: transport.Link = undefined;
    const prepared = login_value.prepare(link, .{}, &buffer, .none);
    try testing.expectEqualStrings(Failure.unavailable.text(), prepared.failure.?);
    // Refused, and the run fails: no credential.
    _ = try credentials_in(arena, base, "config", FUTURE);
    try testing.expect(login_value.renew(link, .{}, &buffer, .none) == null);
    try testing.expectEqual(@as(u32, 1), fake.runs);
}

test "claude login: a test build never reads the Keychain and never starts claude" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    // The process's own login, as a runner makes it: an empty HOME, no config folder, and a
    // `claude` on PATH that would renew.
    var environ: std.process.Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    try environ.put("HOME", base);
    try environ.put("TMPDIR", base);
    try environ.put("PATH", base);
    const claude_exe = try std.fs.path.join(arena, &.{ base, "claude" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = claude_exe, .data = "#!/bin/sh\nexit 0\n" });
    var claude: ClaudeLogin = .init(testing.allocator, io, &environ);
    const reads = test_refused_reads.load(.monotonic);
    const runs = test_refused_runs.load(.monotonic);
    // The Keychain read is refused with a named error instead of silently falling through.
    try testing.expectError(error.RealKeychainInTest, claude.read(arena));
    try testing.expectEqual(reads + 1, test_refused_reads.load(.monotonic));
    try testing.expectError(error.RealKeychainInTest, keychain_read(arena, io, SERVICE));
    try testing.expectEqual(reads + 2, test_refused_reads.load(.monotonic));
    // With an injected fake reader, the home file decides and renewal refuses `claude`.
    claude.source.secret_read = no_secret;
    try expect_failure(.unavailable, try claude.read(arena));
    try testing.expect(!claude.renew_login(true));
    try testing.expectEqual(runs + 1, test_refused_runs.load(.monotonic));
}
