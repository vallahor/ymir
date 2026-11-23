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
const ROOT_TEMPLATE = "/tmp/yh.XXXXXXXX";
const LIVE_TMP_SUFFIX = "/.ymir/local/tmp";
const Dir = std.Io.Dir;

pub const StartError = RootError || Dir.CreateDirPathError || discover.StartError || error{
    FixtureNotBounded,
    SkipZigTest,
};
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
    server_buffer: [Dir.max_path_bytes]u8 = undefined,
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

    /// Checks the root before starting `ymir-server fake-provider FAKE_ARGS` or the host.
    pub fn start(
        fixture: *Fixture,
        gpa: std.mem.Allocator,
        io: std.Io,
        fake_args: []const []const u8,
    ) StartError!void {
        if (builtin.os.tag == .windows) return error.SkipZigTest;
        if (test_options.ymir_server.len == 0) return error.SkipZigTest;
        std.debug.assert(fixture.root_len == 0);
        std.debug.assert(fixture.fake == null);
        std.debug.assert(fixture.host == null);
        const cwd = Dir.cwd();
        fixture.server_len = try cwd.realPathFile(
            io,
            test_options.ymir_server,
            &fixture.server_buffer,
        );
        const server = fixture.server_path();
        fixture.root_len = try make_root(gpa, io, &fixture.root_buffer);
        errdefer fixture.stop(io);
        const root_path = fixture.root();
        var path_buffer: [PATH_BYTES_MAX]u8 = undefined;
        // Bound the project walk for both the private HOME and the project.
        try cwd.createDirPath(io, try std.mem.print(&path_buffer, "{s}/.git", .{root_path}));
        try cwd.createDirPath(io, try std.mem.print(&path_buffer, "{s}/h", .{root_path}));
        try cwd.createDirPath(io, try std.mem.print(&path_buffer, "{s}/p/.git", .{root_path}));
        const home = try std.mem.print(&path_buffer, "{s}/h", .{root_path});
        const project_path = try std.mem.print(&fixture.project_buffer, "{s}/p", .{root_path});
        fixture.project_len = project_path.len;
        if (!std.mem.eql(u8, project_root_of(io, home), root_path)) return error.FixtureNotBounded;
        if (!std.mem.eql(u8, project_root_of(io, project_path), project_path)) {
            return error.FixtureNotBounded;
        }

        var fake_argv: [8][]const u8 = undefined;
        fake_argv[0] = server;
        fake_argv[1] = "fake-provider";
        @memcpy(fake_argv[2..][0..fake_args.len], fake_args);
        var pid_buffer: [24]u8 = undefined;
        const harness_pid = try std.mem.print(&pid_buffer, "{d}", .{self_pid()});
        var environ_map: std.process.Environ.Map = .init(gpa);
        defer environ_map.deinit();
        try environ_map.put("PATH", "/usr/bin:/bin");
        try environ_map.put("HOME", home);
        try environ_map.put("TMPDIR", try std.mem.print(&path_buffer, "{s}/", .{root_path}));
        try environ_map.put(discover.STATE_ENV, root_path);
        try environ_map.put(HARNESS_ENV, harness_pid);
        fixture.fake = try std.process.spawn(io, .{
            .argv = fake_argv[0 .. fake_args.len + 2],
            .cwd = .{ .path = project_path },
            .environ_map = &environ_map,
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
        @memcpy(fixture.url_buffer[0..url.len], url);

        try environ_map.put("YMIR_PROVIDER_FAKE_URL", fixture.url_buffer[0..url.len]);
        try environ_map.put("YMIR_PROVIDER_FAKE_MODELS", "m");
        try environ_map.put("YMIR_MODEL", "fake/m");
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

const RootError = std.process.RunError || Dir.RealPathFileError || Dir.StatFileError ||
    std.mem.PrintError || error{
    FixtureRootInProject,
    FixtureRootInRealHomeState,
    FixtureTmpInProjectState,
    MissingFixtureHome,
    InvalidFixtureRoot,
};

fn make_root(gpa: std.mem.Allocator, io: std.Io, buffer: []u8) RootError!usize {
    if (std.testing.environ.getPosix("TMPDIR")) |temp| try refuse_ambient_tmp(gpa, io, temp);
    const home = std.testing.environ.getPosix("HOME") orelse return error.MissingFixtureHome;
    if (!std.fs.path.isAbsolutePosix(home)) return error.MissingFixtureHome;

    var temp_buffer: [Dir.max_path_bytes]u8 = undefined;
    const cwd = Dir.cwd();
    const temp_len = try cwd.realPathFile(io, "/tmp", &temp_buffer);
    const temp = temp_buffer[0..temp_len];
    if (!std.mem.eql(u8, temp, "/tmp")) {
        if (builtin.os.tag != .macos) return error.InvalidFixtureRoot;
        if (!std.mem.eql(u8, temp, "/private/tmp")) return error.InvalidFixtureRoot;
    }
    try refuse_root(io, temp, home);

    // Never use the agent's scratch or ambient TMPDIR as a runtime root.
    const environ: std.process.Environ.Map = .init(gpa);
    const made = try std.process.run(gpa, io, .{
        .argv = &.{ "/usr/bin/mktemp", "-d", ROOT_TEMPLATE },
        .environ_map = &environ,
        .stdout_limit = .limited(ROOT_TEMPLATE.len + 1),
        .stderr_limit = .limited(PATH_BYTES_MAX),
        .timeout = discover.timeout_of(io, TIMEOUT_MS),
    });
    defer gpa.free(made.stdout);
    defer gpa.free(made.stderr);
    const prefix = "/tmp/yh.";
    if (!made.term.success()) return error.InvalidFixtureRoot;
    if (made.stdout.len != ROOT_TEMPLATE.len + 1) return error.InvalidFixtureRoot;
    if (made.stdout[ROOT_TEMPLATE.len] != '\n') return error.InvalidFixtureRoot;
    if (!std.mem.startsWith(u8, made.stdout, prefix)) return error.InvalidFixtureRoot;
    const created = made.stdout[0..ROOT_TEMPLATE.len];
    for (created[prefix.len..]) |byte| {
        if (!std.ascii.isAlphanumeric(byte)) return error.InvalidFixtureRoot;
    }

    var physical_buffer: [Dir.max_path_bytes]u8 = undefined;
    const length = try cwd.realPathFile(io, created, &physical_buffer);
    const physical = physical_buffer[0..length];
    if (!std.mem.eql(u8, std.fs.path.dirnamePosix(physical) orelse "", temp)) {
        return error.InvalidFixtureRoot;
    }
    if (!std.mem.eql(u8, std.fs.path.basenamePosix(physical), created["/tmp/".len..])) {
        return error.InvalidFixtureRoot;
    }
    try refuse_root(io, physical, home);
    return (try std.mem.print(buffer, "{s}", .{physical})).len;
}

/// Check physical paths before adding the fixture's own .git marker or taking cleanup ownership.
fn refuse_root(io: std.Io, root_path: []const u8, home: []const u8) RootError!void {
    const cwd = Dir.cwd();
    var home_buffer: [Dir.max_path_bytes]u8 = undefined;
    const home_len = try cwd.realPathFile(io, home, &home_buffer);
    var path_buffer: [Dir.max_path_bytes]u8 = undefined;
    const state_path = try std.mem.print(&path_buffer, "{s}/.ymir", .{
        std.mem.trimEnd(u8, home_buffer[0..home_len], "/"),
    });
    if (is_within(root_path, state_path)) return error.FixtureRootInRealHomeState;
    const state_len = cwd.realPathFile(io, state_path, &home_buffer) catch |err| switch (err) {
        error.FileNotFound => 0,
        else => return err,
    };
    if (is_within(root_path, home_buffer[0..state_len])) return error.FixtureRootInRealHomeState;

    var folder = root_path;
    for (0..root_path.len) |_| {
        const marker = try std.mem.print(&path_buffer, "{s}/.git", .{
            std.mem.trimEnd(u8, folder, "/"),
        });
        if (cwd.statFile(io, marker, .{ .follow_symlinks = false })) |_| {
            return error.FixtureRootInProject;
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        }
        folder = std.fs.path.dirnamePosix(folder) orelse return;
    }
    return error.InvalidFixtureRoot;
}

fn is_within(path: []const u8, parent: []const u8) bool {
    if (parent.len == 0 or parent.len > path.len) return false;
    // Use the server's ASCII case rule on macOS, including for a not-yet-created .ymir.
    const prefix = path[0..parent.len];
    const equal = if (builtin.os.tag == .macos)
        std.ascii.eqlIgnoreCase(prefix, parent)
    else
        std.mem.eql(u8, prefix, parent);
    return equal and (path.len == parent.len or path[parent.len] == '/' or parent.len == 1);
}

fn refuse_ambient_tmp(gpa: std.mem.Allocator, io: std.Io, temp: []const u8) RootError!void {
    if (temp.len == 0) return;
    if (temp.len > Dir.max_path_bytes) return error.InvalidFixtureRoot;
    // Reject both the name we inherited and any alias to existing live scratch.
    const spelling = try std.fs.path.resolveAllocPosix(gpa, &.{temp});
    defer gpa.free(spelling);
    try refuse_live_tmp_path(spelling);
    var buffer: [Dir.max_path_bytes]u8 = undefined;
    const length = Dir.cwd().realPathFile(io, temp, &buffer) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    try refuse_live_tmp_path(buffer[0..length]);
}

fn refuse_live_tmp_path(path: []const u8) RootError!void {
    if (path.len > Dir.max_path_bytes) return error.InvalidFixtureRoot;
    var folder = path;
    for (0..path.len) |_| {
        const relative_match = std.ascii.eqlIgnoreCase(folder, LIVE_TMP_SUFFIX[1..]);
        if (relative_match) return error.FixtureTmpInProjectState;
        if (std.ascii.endsWithIgnoreCase(folder, LIVE_TMP_SUFFIX)) {
            return error.FixtureTmpInProjectState;
        }
        folder = std.fs.path.dirnamePosix(folder) orelse return;
    }
}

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

test "fixture: refuses unsafe runtime paths" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "p/run");
    try tmp.dir.writeFile(io, .{ .sub_path = "p/.git", .data = "gitdir: elsewhere\n" });
    try tmp.dir.createDirPath(io, "h/.ymir/run");
    try tmp.dir.createDirPath(io, "p/.ymir/local/tmp/run");
    try tmp.dir.symLink(io, "p/.ymir/local/tmp/run", "temp-alias", .{ .is_directory = true });

    // These are only path probes. No test fixture or child process starts here.
    const live = "/Users/vallahor/projects/ymir";
    const home_env = std.testing.environ.getPosix("HOME") orelse return error.MissingFixtureHome;
    var home_buffer: [Dir.max_path_bytes]u8 = undefined;
    const home_len = try Dir.cwd().realPathFile(io, home_env, &home_buffer);
    var state_buffer: [Dir.max_path_bytes]u8 = undefined;
    const real_state = try std.mem.print(&state_buffer, "{s}/.ymir/probe", .{
        home_buffer[0..home_len],
    });
    try std.testing.expectError(
        error.FixtureRootInRealHomeState,
        refuse_root(io, real_state, home_env),
    );
    if (Dir.cwd().statFile(io, live ++ "/.git", .{})) |_| {
        try std.testing.expectError(error.FixtureRootInProject, refuse_root(io, live, home_env));
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    }
    try std.testing.expectError(
        error.FixtureTmpInProjectState,
        refuse_ambient_tmp(gpa, io, live ++ LIVE_TMP_SUFFIX),
    );
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);
    const home = try std.mem.print(&home_buffer, "{s}/h", .{base});
    var path_buffer: [Dir.max_path_bytes]u8 = undefined;
    const project = try std.mem.print(&path_buffer, "{s}/p/run", .{base});
    try std.testing.expectError(error.FixtureRootInProject, refuse_root(io, project, home));
    const state = try std.mem.print(&path_buffer, "{s}/h/.ymir/run", .{base});
    try std.testing.expectError(error.FixtureRootInRealHomeState, refuse_root(io, state, home));
    const temp = try std.mem.print(&path_buffer, "{s}/p/.ymir/local/tmp/missing/", .{base});
    try std.testing.expectError(error.FixtureTmpInProjectState, refuse_ambient_tmp(gpa, io, temp));
    const alias = try std.mem.print(&path_buffer, "{s}/temp-alias", .{base});
    try std.testing.expectError(error.FixtureTmpInProjectState, refuse_ambient_tmp(gpa, io, alias));
}

fn kill_late(io: std.Io, pid: std.posix.pid_t, ended: *const std.atomic.Value(bool)) void {
    for (0..TIMEOUT_MS / STOP_POLL_MS) |_| {
        if (ended.load(.acquire)) return;
        io.sleep(.fromMilliseconds(STOP_POLL_MS), .awake) catch return;
    }
    std.log.warn("client test: the host did not end in {d} ms: SIGKILL", .{TIMEOUT_MS});
    std.posix.kill(-pid, .KILL) catch {};
}
