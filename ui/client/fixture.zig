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
        var random: [4]u8 = undefined;
        io.random(&random);
        const base = std.testing.environ.getPosix("YMIR_SCRATCH") orelse "/tmp";
        const root_path = try std.mem.print(&fixture.root_buffer, "{s}/yc_{x:0>8}", .{
            base, std.mem.readInt(u32, &random, .little),
        });
        fixture.root_len = root_path.len;
        errdefer fixture.stop(io);
        const cwd = std.Io.Dir.cwd();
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
