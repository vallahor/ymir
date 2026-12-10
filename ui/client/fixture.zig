//! A real host for tests: the ymir-server binary built with the tests, started as a host on a
//! private root with the fake provider. Each test owns its host, its HOME and its state, under a
//! short /tmp root (a Unix socket path holds about 100 bytes). The client's tests and the app's
//! tests use it; a module built with no server binary skips them. The host listens in the
//! fixture's state folder (`ROOT/s/run/host`), where a client with `YMIR_STATE_DIR=ROOT/s` looks.

const std = @import("std");
const builtin = @import("builtin");
const test_options = @import("test_options");
const discover = @import("discover.zig");
pub const safe_root = @import("safe_root");

pub const TIMEOUT_MS: u32 = 20_000;
const PATH_BYTES_MAX = 96;
/// The test harness of the server's lifeline (server/src/platform/lifeline.zig): a host, its
/// runners and a host that ymir-tui starts end when the test process is gone, also when the
/// test process was killed and ran no teardown.
pub const HARNESS_ENV = safe_root.HARNESS_ENV;
const STOP_POLL_MS = 10;

/// A private root with a HOME and a project, the fake provider and a host.
pub const Fixture = struct {
    root_buffer: [PATH_BYTES_MAX]u8 = undefined,
    root_len: usize = 0,
    project_buffer: [PATH_BYTES_MAX]u8 = undefined,
    project_len: usize = 0,
    state_buffer: [PATH_BYTES_MAX]u8 = undefined,
    state_len: usize = 0,
    /// The server binary's absolute path: the host starts in the project folder.
    server_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined,
    server_len: usize = 0,
    /// Keep the serialized provider request under the private root for context tests.
    capture_body: bool = false,
    /// The host's own model (`YMIR_MODEL=fake/m`); false: the host has none, as a user's host
    /// with providers and no model setting.
    host_model: bool = true,
    /// The host's state folder in place of `ROOT/s`. A trust store needs a state folder with
    /// no folder above it open to others, so not one under /tmp: a test that saves trust
    /// gives a folder under its own temporary folder. The host still listens under the root.
    state_override: []const u8 = "",
    fake: ?std.process.Child = null,
    host: ?discover.Host = null,

    pub const BODY_FILE = "call-body.json";

    pub fn root(fixture: *const Fixture) []const u8 {
        return fixture.root_buffer[0..fixture.root_len];
    }

    pub fn project(fixture: *const Fixture) []const u8 {
        return fixture.project_buffer[0..fixture.project_len];
    }

    pub fn state_dir(fixture: *const Fixture) []const u8 {
        if (fixture.state_override.len > 0) return fixture.state_override;
        return fixture.state_buffer[0..fixture.state_len];
    }

    /// The server binary's absolute path.
    pub fn server_path(fixture: *const Fixture) []const u8 {
        return fixture.server_buffer[0..fixture.server_len];
    }

    /// Makes the root, starts `ymir-server fake-provider FAKE_ARGS`, then the host.
    pub fn start(
        fixture: *Fixture,
        gpa: std.mem.Allocator,
        io: std.Io,
        fake_args: []const []const u8,
    ) !void {
        // skip: requires POSIX (not supported on Windows).
        if (builtin.os.tag == .windows) return error.SkipZigTest;
        // skip: missing test_options.ymir_server build artifact.
        if (test_options.ymir_server.len == 0) return error.SkipZigTest;
        std.debug.assert(fixture.root_len == 0);
        std.debug.assert(fixture.fake == null);
        std.debug.assert(fixture.host == null);
        const cwd = std.Io.Dir.cwd();
        fixture.server_len = try cwd.realPathFile(
            io,
            test_options.ymir_server,
            &fixture.server_buffer,
        );
        const server = fixture.server_path();
        const root_path = try safe_root.create_host_root(gpa, io);
        defer gpa.free(root_path);
        @memcpy(fixture.root_buffer[0..root_path.len], root_path);
        fixture.root_len = root_path.len;
        errdefer fixture.stop(io);
        const project_path = try std.mem.print(&fixture.project_buffer, "{s}/p", .{root_path});
        const state = try std.mem.print(&fixture.state_buffer, "{s}/s", .{root_path});
        var home_buffer: [PATH_BYTES_MAX]u8 = undefined;
        const home = try std.mem.print(&home_buffer, "{s}/h", .{root_path});
        var socket_buffer: [PATH_BYTES_MAX]u8 = undefined;
        const socket = try std.mem.print(&socket_buffer, "{s}/run/host/server.sock", .{state});
        var body_buffer: [PATH_BYTES_MAX]u8 = undefined;
        const body = try std.mem.print(&body_buffer, "{s}/" ++ BODY_FILE, .{root_path});
        const paths: []const []const u8 = &.{ project_path, home, state, socket, root_path, body };
        try safe_root.require(gpa, io, .{ .root = root_path, .paths = paths });
        if (fixture.state_override.len > 0) {
            try safe_root.require(gpa, io, .{ .root = fixture.state_override });
        }
        fixture.project_len = project_path.len;
        fixture.state_len = state.len;
        try cwd.createDir(io, home, .default_dir);
        try init_project(gpa, io, root_path, project_path);

        var pid_buffer: [24]u8 = undefined;
        const harness = try std.mem.print(&pid_buffer, "{d}", .{self_pid()});
        var extra_buf: [3]safe_root.EnvPair = undefined;
        var extra_len: usize = 0;
        if (fixture.capture_body) {
            extra_buf[extra_len] = .{ .name = "YMIR_CALL_BODY", .value = body };
            extra_len += 1;
        }
        extra_buf[extra_len] = .{ .name = "YMIR_PROVIDER_FAKE_MODELS", .value = "m" };
        extra_len += 1;
        if (fixture.host_model) {
            extra_buf[extra_len] = .{ .name = "YMIR_MODEL", .value = "fake/m" };
            extra_len += 1;
        }
        const env_config: safe_root.IsolatedEnv = .{
            .root = root_path,
            .home = home,
            .tmp = root_path,
            .state_dir = fixture.state_dir(),
            .project = project_path,
            .extra_paths = &.{ socket, body },
            .separate_state_root = fixture.state_override.len > 0,
            .harness = harness,
            .extra_env = extra_buf[0..extra_len],
        };
        var environ_map = try safe_root.build_isolated_env(gpa, io, env_config);
        defer environ_map.deinit();

        var fake_argv: [8][]const u8 = undefined;
        if (fake_args.len > fake_argv.len - 2) return error.TooManyArgs;
        fake_argv[0] = server;
        fake_argv[1] = "fake-provider";
        @memcpy(fake_argv[2..][0..fake_args.len], fake_args);
        fixture.fake = try safe_root.spawn_isolated(gpa, io, env_config, .{
            .argv = fake_argv[0 .. fake_args.len + 2],
            .cwd = .{ .path = project_path },
            .stdin = .ignore,
            .stdout = .pipe,
            .stderr = .ignore,
        });
        var line_buffer: [discover.LINE_BYTES_MAX]u8 = undefined;
        const url = try discover.wait_line(
            io,
            fixture.fake.?.stdout.?,
            "listening on ",
            &line_buffer,
            discover.timeout_of(io, TIMEOUT_MS),
        );
        try environ_map.put("YMIR_PROVIDER_FAKE_URL", url);
        var listen_buffer: [PATH_BYTES_MAX + "unix:/run/host".len]u8 = undefined;
        const listen = try std.mem.print(&listen_buffer, "unix:{s}/run/host", .{state});
        const own_state: []const []const u8 = &.{ "--project", project_path, "--state", state };
        const args: []const []const u8 = if (fixture.state_override.len > 0) &.{
            "--project", project_path, "--state", fixture.state_override, "--listen", listen,
        } else own_state;
        fixture.host = try discover.start_host(io, .{
            .server_path = server,
            .args = args,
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

/// Initializes a real repository inside a private fixture root, without live Git settings.
pub fn init_project(gpa: std.mem.Allocator, io: std.Io, root: []const u8, project: []const u8) !void {
    try safe_root.require(gpa, io, .{ .root = root, .paths = &.{project} });
    try std.Io.Dir.cwd().createDir(io, project, .default_dir);
    try safe_root.init_git(gpa, io, root, project);
    try safe_root.require(gpa, io, .{ .root = root, .project = project });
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
