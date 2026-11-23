//! A real host for tests: the ymir-server binary built with the tests, started as a host on a
//! private root with the fake provider. Each test owns its host, its HOME and its state, under a
//! short /tmp root (a Unix socket path holds about 100 bytes). The client's tests and the app's
//! tests use it; a module built with no server binary skips them. The host listens in the
//! socket folder of the state layout under the root (`ROOT/run/host`), so a client with
//! `YMIR_STATE_DIR=ROOT` finds it as it finds the host of a machine.

const std = @import("std");
const test_options = @import("test_options");
const discover = @import("discover.zig");

pub const TIMEOUT_MS: u32 = 20_000;
const PATH_BYTES_MAX = 96;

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
        const cwd = std.Io.Dir.cwd();
        var path_buffer: [PATH_BYTES_MAX]u8 = undefined;
        try cwd.createDirPath(io, try std.mem.print(&path_buffer, "{s}/h", .{root_path}));
        try cwd.createDirPath(io, try std.mem.print(&path_buffer, "{s}/p/.git", .{root_path}));
        fixture.project_len = (try std.mem.print(&fixture.project_buffer, "{s}/p", .{root_path})).len;

        var fake_argv: [8][]const u8 = undefined;
        fake_argv[0] = server;
        fake_argv[1] = "fake-provider";
        @memcpy(fake_argv[2..][0..fake_args.len], fake_args);
        fixture.fake = try std.process.spawn(io, .{
            .argv = fake_argv[0 .. fake_args.len + 2],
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

    pub fn stop(fixture: *Fixture, io: std.Io) void {
        if (fixture.host) |*host| {
            const term = host.stop(io) catch |err| switch (err) {
                error.AccessDenied, error.Canceled, error.Unexpected => std.process.Child.Term{ .unknown = 0 },
            };
            if (!term.success()) std.log.warn("client test: the host ended: {f}", .{term});
        }
        if (fixture.fake) |*fake| fake.kill(io);
        if (fixture.root_len > 0) std.Io.Dir.cwd().deleteTree(io, fixture.root()) catch |err|
            std.log.warn("client test: {s} stays: {t}", .{ fixture.root(), err });
    }
};
