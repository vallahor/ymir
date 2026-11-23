//! A real host for tests: the ymir-server binary built with the tests, started as a host on a
//! private root with the fake provider. Each test owns its host, its HOME and its state, under a
//! short /tmp root (a Unix socket path holds about 100 bytes). The client's tests and the app's
//! tests use it; a module built with no server binary skips them. The host listens in the
//! socket folder of the state layout under the root (`ROOT/run/host`), so a client with
//! `YMIR_STATE_DIR=ROOT` finds it as it finds the host of a machine.

const std = @import("std");
const builtin = @import("builtin");
const test_options = @import("test_options");
const discover = @import("discover.zig");

pub const TIMEOUT_MS: u32 = 20_000;
const PATH_BYTES_MAX = 96;
/// Each fixture root is a fresh folder `ROOT_BASE/yh.XXXXXXXX`, as `mktemp -d /tmp/yh.XXXXXXXX`
/// makes: never under a project, the user's state or the caller's TMPDIR.
pub const ROOT_BASE = "/tmp";
const ROOT_NAME_BYTES = 8;
const ROOT_NAME_CHARS = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789";
/// The most folders above a root that the refusal checks for a project.
const ROOT_DEPTH_MAX = 64;

/// Why a fixture root is refused: a host on it could write into live state.
pub const Refusal = enum {
    /// Under the user's real `~/.ymir`.
    real_state,
    /// Under a `.ymir` folder (a project's `.ymir/local`, its `tmp` or a worktree).
    ymir_state,
    /// Under a folder with `.git`: a live project.
    live_project,
};

/// The refusal of `root` for a fixture, or null: a fixture may make it. `home` is the test
/// process's HOME. The check is on the path and on the folders above it: `root` need not exist.
pub fn root_refusal(io: std.Io, root: []const u8, home: []const u8) ?Refusal {
    if (home.len > 0) {
        var state_buffer: [PATH_BYTES_MAX * 4]u8 = undefined;
        const state = std.mem.print(&state_buffer, "{s}/.ymir", .{
            std.mem.trimEnd(u8, home, "/"),
        }) catch return .real_state;
        if (under(root, state)) return .real_state;
    }
    var parts = std.mem.splitScalar(u8, root, '/');
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, ".ymir")) return .ymir_state;
    }
    var at: []const u8 = std.fs.path.dirname(root) orelse return null;
    var git_buffer: [PATH_BYTES_MAX * 4]u8 = undefined;
    for (0..ROOT_DEPTH_MAX) |_| {
        const git = std.mem.print(&git_buffer, "{s}/.git", .{
            std.mem.trimEnd(u8, at, "/"),
        }) catch return .live_project;
        if (std.Io.Dir.cwd().access(io, git, .{})) {
            return .live_project;
        } else |_| {}
        at = std.fs.path.dirname(at) orelse return null;
    }
    return .live_project;
}

/// `path` is `folder` or inside it.
fn under(path: []const u8, folder: []const u8) bool {
    if (!std.mem.startsWith(u8, path, folder)) return false;
    return path.len == folder.len or path[folder.len] == '/';
}
/// The test harness of the server's lifeline (server/src/platform/lifeline.zig): a host, its
/// runners and a host that ymir-tui starts end when the test process is gone, also when the
/// test process was killed and ran no teardown.
pub const HARNESS_ENV = "YMIR_PROC_HARNESS";
const STOP_POLL_MS = 10;

/// A private root with a HOME and a project, the fake provider and a host.
pub const Fixture = struct {
    root_buffer: [PATH_BYTES_MAX]u8 = undefined,
    root_len: usize = 0,
    project_buffer: [PATH_BYTES_MAX]u8 = undefined,
    project_len: usize = 0,
    url_buffer: [128]u8 = undefined,
    /// The server binary's absolute path: the host starts in the project folder.
    server_buffer: [1024]u8 = undefined,
    server_len: usize = 0,
    /// Keep the serialized provider request under the private root for context tests.
    capture_body: bool = false,
    fake: ?std.process.Child = null,
    host: ?discover.Host = null,

    pub const BODY_FILE = "call-body.json";

    pub fn root(fixture: *const Fixture) []const u8 {
        return fixture.root_buffer[0..fixture.root_len];
    }

    pub fn project(fixture: *const Fixture) []const u8 {
        return fixture.project_buffer[0..fixture.project_len];
    }

    /// The server binary's absolute path.
    pub fn server_path(fixture: *const Fixture) []const u8 {
        return fixture.server_buffer[0..fixture.server_len];
    }

    /// Makes the root, starts `ymir-server fake-provider FAKE_ARGS`, then the host.
    pub fn start(fixture: *Fixture, gpa: std.mem.Allocator, io: std.Io, fake_args: []const []const u8) !void {
        if (test_options.ymir_server.len == 0) return error.SkipZigTest;
        fixture.server_len = try std.Io.Dir.cwd().realPathFile(io, test_options.ymir_server, &fixture.server_buffer);
        const server = fixture.server_path();
        var random: [ROOT_NAME_BYTES]u8 = undefined;
        io.random(&random);
        var name: [ROOT_NAME_BYTES]u8 = undefined;
        for (&name, random) |*char, byte| char.* = ROOT_NAME_CHARS[byte % ROOT_NAME_CHARS.len];
        const root_path = try std.mem.print(&fixture.root_buffer, ROOT_BASE ++ "/yh.{s}", .{name});
        const home_env = std.testing.environ.getPosix("HOME") orelse "";
        if (root_refusal(io, root_path, home_env)) |refusal| {
            const why = "client test: the fixture root {s} is refused: {t}";
            std.log.err(why, .{ root_path, refusal });
            return error.UnsafeRoot;
        }
        const cwd = std.Io.Dir.cwd();
        // A fresh folder: an existing one is never taken (or removed by `stop`).
        try cwd.createDir(io, root_path, .default_dir);
        fixture.root_len = root_path.len;
        errdefer fixture.stop(io);
        var path_buffer: [PATH_BYTES_MAX]u8 = undefined;
        // The root's .git ends the project walk of every folder in the fixture: a fixture
        // under a git checkout never takes the checkout (and its .ymir/local) as its project.
        try cwd.createDirPath(io, try std.mem.print(&path_buffer, "{s}/.git", .{root_path}));
        try cwd.createDirPath(io, try std.mem.print(&path_buffer, "{s}/h", .{root_path}));
        try cwd.createDirPath(io, try std.mem.print(&path_buffer, "{s}/p/.git", .{root_path}));
        fixture.project_len = (try std.mem.print(&fixture.project_buffer, "{s}/p", .{root_path})).len;
        const home = try std.mem.print(&path_buffer, "{s}/h", .{root_path});
        if (!std.mem.eql(u8, project_root_of(io, home), root_path)) return error.FixtureNotBounded;
        const project_path = fixture.project();
        if (!std.mem.eql(u8, project_root_of(io, project_path), project_path)) {
            return error.FixtureNotBounded;
        }

        var fake_argv: [8][]const u8 = undefined;
        fake_argv[0] = server;
        fake_argv[1] = "fake-provider";
        @memcpy(fake_argv[2..][0..fake_args.len], fake_args);
        var pid_buffer: [24]u8 = undefined;
        const harness_pid = try std.mem.print(&pid_buffer, "{d}", .{self_pid()});
        var fake_environ: std.process.Environ.Map = .init(gpa);
        defer fake_environ.deinit();
        try fake_environ.put("PATH", "/usr/bin:/bin");
        try fake_environ.put(HARNESS_ENV, harness_pid);
        fixture.fake = try std.process.spawn(io, .{
            .argv = fake_argv[0 .. fake_args.len + 2],
            .environ_map = &fake_environ,
            .stdin = .ignore,
            .stdout = .pipe,
            .stderr = .ignore,
        });
        var line_buffer: [discover.LINE_BYTES_MAX]u8 = undefined;
        const url = try discover.wait_line(io, fixture.fake.?.stdout.?, "listening on ", &line_buffer, discover.timeout_of(io, TIMEOUT_MS));
        @memcpy(fixture.url_buffer[0..url.len], url);

        var environ_map: std.process.Environ.Map = .init(gpa);
        defer environ_map.deinit();
        try environ_map.put("PATH", "/usr/bin:/bin");
        try environ_map.put("HOME", try std.mem.print(&path_buffer, "{s}/h", .{root_path}));
        try environ_map.put("TMPDIR", try std.mem.print(&path_buffer, "{s}/", .{root_path}));
        try environ_map.put("YMIR_PROVIDER_FAKE_URL", fixture.url_buffer[0..url.len]);
        try environ_map.put("YMIR_PROVIDER_FAKE_MODELS", "m");
        try environ_map.put("YMIR_MODEL", "fake/m");
        try environ_map.put(HARNESS_ENV, harness_pid);
        if (fixture.capture_body) {
            const path = try std.mem.print(&path_buffer, "{s}/" ++ BODY_FILE, .{root_path});
            try environ_map.put("YMIR_CALL_BODY", path);
        }
        var listen_buffer: [PATH_BYTES_MAX]u8 = undefined;
        const listen = try std.mem.print(&listen_buffer, "unix:{s}/run/host", .{root_path});
        fixture.host = try discover.start_host(io, .{
            .server_path = server,
            .args = &.{ "--listen", listen, "--project", fixture.project() },
            .environ_map = &environ_map,
            .cwd = fixture.project(),
            .timeout_ms = TIMEOUT_MS,
        });
    }

    /// Ends the host, its runners and the fake provider, and removes the root. A second call
    /// does nothing.
    pub fn stop(fixture: *Fixture, io: std.Io) void {
        if (fixture.host) |*host| end_host(host, io);
        fixture.host = null;
        if (fixture.fake) |*fake| fake.kill(io);
        fixture.fake = null;
        if (fixture.root_len > 0) std.Io.Dir.cwd().deleteTree(io, fixture.root()) catch |err|
            std.log.warn("client test: {s} stays: {t}", .{ fixture.root(), err });
        fixture.root_len = 0;
    }
};

/// The pid of the test process, for `HARNESS_ENV`.
pub fn self_pid() i64 {
    return switch (builtin.os.tag) {
        .linux => std.os.linux.getpid(),
        .windows => 0,
        else => std.c.getpid(),
    };
}

/// The project root the host takes for `folder` (`project_root` in
/// server/src/platform/paths.zig): the first folder at or above it with a `.git` entry; with
/// none, `folder` itself.
fn project_root_of(io: std.Io, folder: []const u8) []const u8 {
    var at: []const u8 = folder;
    var git_buffer: [PATH_BYTES_MAX + 8]u8 = undefined;
    while (true) {
        const git = std.mem.print(&git_buffer, "{s}/.git", .{at}) catch return folder;
        if (std.Io.Dir.cwd().access(io, git, .{})) {
            return at;
        } else |_| {}
        at = std.fs.path.dirname(at) orelse return folder;
    }
}

/// SIGTERM ends the host and its runners, which are in its process group. A host that has not
/// ended after `TIMEOUT_MS` gets SIGKILL to its group, so its stop never holds the test; what
/// stays in the group after the host's end gets SIGKILL too.
fn end_host(host: *discover.Host, io: std.Io) void {
    if (builtin.os.tag == .windows) return host.child.kill(io);
    const pid = host.child.id orelse return;
    var ended: std.atomic.Value(bool) = .init(false);
    const watchdog = std.Thread.spawn(.{}, kill_late, .{ io, pid, &ended }) catch |err| blk: {
        std.log.warn("client test: no stop watchdog: {t}", .{err});
        break :blk null;
    };
    const Term = std.process.Child.Term;
    const term = host.stop(io) catch |err| switch (err) {
        error.AccessDenied, error.Canceled, error.Unexpected => Term{ .unknown = 0 },
    };
    ended.store(true, .release);
    if (watchdog) |thread| thread.join();
    if (!term.success()) std.log.warn("client test: the host ended: {f}", .{term});
    std.posix.kill(-pid, .KILL) catch {};
}

fn kill_late(io: std.Io, pid: std.posix.pid_t, ended: *const std.atomic.Value(bool)) void {
    for (0..TIMEOUT_MS / STOP_POLL_MS) |_| {
        if (ended.load(.acquire)) return;
        io.sleep(.fromMilliseconds(STOP_POLL_MS), .awake) catch return;
    }
    std.log.warn("client test: the host did not end in {d} ms: SIGKILL", .{TIMEOUT_MS});
    std.posix.kill(-pid, .KILL) catch {};
}

test "fixture: a root under the live project, the real ~/.ymir or a .ymir tmp is refused" {
    const io = std.testing.io;
    const expectEqual = std.testing.expectEqual;
    // The real ~/.ymir, by the test process's HOME and by a given one.
    const home = std.testing.environ.getPosix("HOME") orelse "/home/user";
    var path_buffer: [PATH_BYTES_MAX * 4]u8 = undefined;
    const real = try std.mem.print(&path_buffer, "{s}/.ymir/yh.abcdefgh", .{home});
    try expectEqual(Refusal.real_state, root_refusal(io, real, home).?);
    try expectEqual(Refusal.real_state, root_refusal(io, "/u/x/.ymir", "/u/x/").?);
    // A TMPDIR under a project's .ymir/local/tmp, with any HOME.
    const local_tmp = "/Users/vallahor/projects/ymir/.ymir/local/tmp/yh.abcdefgh";
    try expectEqual(Refusal.ymir_state, root_refusal(io, local_tmp, "/u/x").?);
    // A root under the live project: the test runs in this checkout (a worktree of it is under
    // its .ymir, which is refused first).
    var cwd_buffer: [1024]u8 = undefined;
    const cwd_len = try std.Io.Dir.cwd().realPath(io, &cwd_buffer);
    var live_buffer: [1100]u8 = undefined;
    const live = try std.mem.print(&live_buffer, "{s}/yh.abcdefgh", .{cwd_buffer[0..cwd_len]});
    try std.testing.expect(root_refusal(io, live, "/u/x") != null);

    // A project made here: a root in it is refused, a root next to it is not.
    var fixture: Fixture = .{};
    var random: [ROOT_NAME_BYTES]u8 = undefined;
    io.random(&random);
    var name: [ROOT_NAME_BYTES]u8 = undefined;
    for (&name, random) |*char, byte| char.* = ROOT_NAME_CHARS[byte % ROOT_NAME_CHARS.len];
    const base = try std.mem.print(&fixture.root_buffer, ROOT_BASE ++ "/yh.{s}", .{name});
    try expectEqual(@as(?Refusal, null), root_refusal(io, base, "/u/x"));
    const cwd = std.Io.Dir.cwd();
    try cwd.createDir(io, base, .default_dir);
    defer cwd.deleteTree(io, base) catch {};
    var inner_buffer: [PATH_BYTES_MAX * 2]u8 = undefined;
    const inner = try std.mem.print(&inner_buffer, "{s}/p/yh.inner", .{base});
    try expectEqual(@as(?Refusal, null), root_refusal(io, inner, "/u/x"));
    var git_buffer: [PATH_BYTES_MAX * 2]u8 = undefined;
    try cwd.createDirPath(io, try std.mem.print(&git_buffer, "{s}/p/.git", .{base}));
    try expectEqual(Refusal.live_project, root_refusal(io, inner, "/u/x").?);
    // Names that only look like state are not refused.
    try expectEqual(@as(?Refusal, null), root_refusal(io, "/tmp/yh.ymir", "/u/x"));
    try expectEqual(@as(?Refusal, null), root_refusal(io, "/tmp/.ymirish/yh.a", "/tmp"));
}
