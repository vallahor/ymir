//! `ymir-server net-relay`: the network route of a bwrap sandbox. bwrap unshares the network,
//! so the namespace has only its own loopback; the proxy listens outside on a Unix socket that
//! bwrap binds in. The relay brings up the loopback, listens on 127.0.0.1 on the proxy's two
//! port numbers, forwards each connection to the socket, and starts the shell command as its
//! child. It exits with the command's exit code, so it lives exactly as long as the shell.
//!
//! When a port does not open, the relay writes one warning line with the cause to stderr and
//! runs the command anyway: the namespace keeps only its loopback, so the allowlist network is
//! closed, never open.

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const Io = std.Io;
const IpAddress = Io.net.IpAddress;
const UnixAddress = Io.net.UnixAddress;
const Stream = Io.net.Stream;
const proxy = @import("proxy.zig");

pub const USAGE =
    "usage: ymir-server net-relay --socket PATH --listen HTTP_PORT,SOCKS_PORT -- COMMAND " ++
    "[ARG...]\n";
pub const EXIT_USAGE: u8 = 2;
/// The exit code when the command does not start, as a shell gives.
pub const EXIT_NOT_STARTED: u8 = 127;
/// The most words of the command.
const COMMAND_WORDS_MAX = 4096;
/// Bounds the accept loop; the relay lives as long as the shell.
const ACCEPTS_MAX: u64 = 1 << 40;
const BUFFER_SIZE = 16 * 1024;

pub const Args = struct {
    /// The proxy's Unix socket, bound into the sandbox at the same path.
    socket: []const u8,
    /// The HTTP and the SOCKS5 port.
    ports: [2]u16,
    command: []const []const u8,
};

/// The options of `net-relay`; `--` starts the command.
const Option = enum { @"--", @"--socket", @"--listen" };

/// The arguments after `net-relay`; null: not the usage.
pub fn parse(args: []const []const u8) ?Args {
    var socket: ?[]const u8 = null;
    var ports: ?[2]u16 = null;
    var index: usize = 0;
    while (index < args.len) : (index += 2) {
        const option = std.meta.stringToEnum(Option, args[index]) orelse return null;
        if (option == .@"--") {
            const command = args[index + 1 ..];
            if (command.len == 0 or command.len > COMMAND_WORDS_MAX) return null;
            return .{
                .socket = socket orelse return null,
                .ports = ports orelse return null,
                .command = command,
            };
        }
        if (index + 1 >= args.len) return null;
        const value = args[index + 1];
        switch (option) {
            .@"--" => unreachable,
            .@"--socket" => {
                if (value.len == 0) return null;
                socket = value;
            },
            .@"--listen" => ports = parse_ports(value) orelse return null,
        }
    }
    return null;
}

/// `HTTP,SOCKS`: two port numbers, neither 0.
fn parse_ports(text: []const u8) ?[2]u16 {
    const comma = std.mem.findScalar(u8, text, ',') orelse return null;
    const http = std.fmt.parseInt(u16, text[0..comma], 10) catch return null;
    const socks = std.fmt.parseInt(u16, text[comma + 1 ..], 10) catch return null;
    if (http == 0 or socks == 0) return null;
    return .{ http, socks };
}

/// Why the relay did not open: the port (0: the socket path) and the error's name.
pub const Failure = struct {
    port: u16,
    cause: []const u8,
};

/// The one line the shell's output gets when the relay did not open.
pub fn write_warning(writer: *Io.Writer, failure: Failure) Io.Writer.Error!void {
    if (failure.port == 0) {
        try writer.print("ymir sandbox: the network relay did not start ({s}): the allowlist " ++
            "network is closed (only the namespace loopback).\n", .{failure.cause});
    } else {
        try writer.print("ymir sandbox: the network relay could not open 127.0.0.1:{d} ({s}): " ++
            "the allowlist network is closed (only the namespace loopback).\n", .{
            failure.port,
            failure.cause,
        });
    }
}

pub const Relay = struct {
    socket: UnixAddress,
    servers: [2]Io.net.Server,
    /// The ports in use (a 0 asked for gets a free port: tests use that).
    ports: [2]u16,
    connections: std.atomic.Value(u32) = .init(0),
    /// One group per accept loop: each loop is the only one that adds to its group.
    groups: [2]Io.Group = .{ .init, .init },
    accepting: [2]?Io.Future(void) = .{ null, null },

    pub const Opened = union(enum) { relay: Relay, failed: Failure };

    /// Listens on both ports of 127.0.0.1; both open, or neither. `socket` must outlive the
    /// relay.
    pub fn open(io: Io, socket: []const u8, ports: [2]u16) Opened {
        const address = UnixAddress.init(
            socket,
        ) catch |err| return .{ .failed = .{ .port = 0, .cause = @errorName(err) } };
        var servers: [2]Io.net.Server = undefined;
        for (ports, 0..) |port, index| {
            const local = IpAddress.parseIp4("127.0.0.1", port) catch unreachable;
            servers[index] = local.listen(io, .{}) catch |err| {
                for (servers[0..index]) |*server| server.deinit(io);
                return .{ .failed = .{ .port = port, .cause = @errorName(err) } };
            };
        }
        return .{ .relay = .{
            .socket = address,
            .servers = servers,
            .ports = .{ servers[0].socket.address.getPort(), servers[1].socket.address.getPort() },
        } };
    }

    /// Starts the two accept loops. The relay must not move until `deinit`.
    pub fn start(relay: *Relay, io: Io) Io.ConcurrentError!void {
        assert(relay.accepting[0] == null);
        relay.accepting[0] = try io.concurrent(accept_loop, .{ relay, io, @as(u1, 0) });
        relay.accepting[1] = try io.concurrent(accept_loop, .{ relay, io, @as(u1, 1) });
    }

    /// Stops the loops, ends every open connection and closes the ports.
    pub fn deinit(relay: *Relay, io: Io) void {
        for (&relay.accepting) |*slot| {
            if (slot.*) |*future| future.cancel(io);
            slot.* = null;
        }
        for (&relay.groups) |*group| group.cancel(io);
        for (&relay.servers) |*server| server.deinit(io);
        relay.* = undefined;
    }
};

fn accept_loop(relay: *Relay, io: Io, index: u1) void {
    var accepted: u64 = 0;
    while (accepted < ACCEPTS_MAX) : (accepted += 1) {
        const stream = relay.servers[index].accept(io) catch |err| switch (err) {
            error.ConnectionAborted, error.WouldBlock => continue,
            error.SystemResources, error.ProcessFdQuotaExceeded, error.SystemFdQuotaExceeded => {
                // Out of descriptors: wait for connections to end instead of spinning.
                io.sleep(.fromMilliseconds(10), .awake) catch return;
                continue;
            },
            else => return,
        };
        if (relay.connections.fetchAdd(1, .monotonic) >= proxy.CONNECTIONS_MAX) {
            _ = relay.connections.fetchSub(1, .monotonic);
            stream.close(io);
            continue;
        }
        relay.groups[index].concurrent(io, forward, .{ relay, io, stream }) catch {
            _ = relay.connections.fetchSub(1, .monotonic);
            stream.close(io);
        };
    }
}

/// Copies one connection to the proxy's socket and back; the proxy reads the protocol from
/// the first byte.
fn forward(relay: *Relay, io: Io, client: Stream) void {
    defer {
        client.close(io);
        _ = relay.connections.fetchSub(1, .monotonic);
    }
    const upstream = relay.socket.connect(io) catch return;
    defer upstream.close(io);
    var in_buffer: [BUFFER_SIZE]u8 = undefined;
    var out_buffer: [BUFFER_SIZE]u8 = undefined;
    var reader = client.reader(io, &in_buffer);
    var writer = client.writer(io, &out_buffer);
    proxy.relay(io, &reader.interface, &writer.interface, client, upstream);
}

/// Brings up `lo` in the network namespace (Linux; elsewhere the loopback is always up). A
/// failure is not reported here: the port open that follows names it.
fn loopback_up() void {
    if (comptime builtin.os.tag != .linux) return;
    const linux = std.os.linux;
    const opened = linux.socket(linux.AF.INET, linux.SOCK.DGRAM | linux.SOCK.CLOEXEC, 0);
    if (linux.errno(opened) != .SUCCESS) return;
    const fd: linux.fd_t = @intCast(opened);
    defer _ = linux.close(fd);
    var request = std.mem.zeroes(linux.ifreq);
    @memcpy(request.ifrn.name[0..2], "lo");
    if (linux.errno(linux.ioctl(fd, linux.SIOCGIFFLAGS, @intFromPtr(&request))) != .SUCCESS) return;
    request.ifru.flags.UP = true;
    request.ifru.flags.RUNNING = true;
    // A refusal shows as the failed port open.
    _ = linux.ioctl(fd, linux.SIOCSIFFLAGS, @intFromPtr(&request));
}

/// Runs the command with the relay's own standard streams and gives its exit code: the code
/// itself, 128 + the signal number for a signal, 127 when it does not start.
pub fn run_command(io: Io, command: []const []const u8, err: *Io.Writer) Io.Writer.Error!u8 {
    assert(command.len > 0);
    var child = std.process.spawn(io, .{ .argv = command }) catch |spawn_error| {
        try err.print(
            "ymir-server net-relay: {s} did not start ({s})\n",
            .{ command[0], @errorName(spawn_error) },
        );
        return EXIT_NOT_STARTED;
    };
    const term = child.wait(io) catch |wait_error| {
        child.kill(io);
        try err.print(
            "ymir-server net-relay: the wait for {s} failed ({s})\n",
            .{ command[0], @errorName(wait_error) },
        );
        return 1;
    };
    return exit_code(term);
}

fn exit_code(term: std.process.Child.Term) u8 {
    return switch (term) {
        .exited => |code| code,
        .signal => |signal| if (comptime builtin.os.tag == .windows)
            1
        else
            128 +% @as(u8, @truncate(@backingInt(signal))),
        .stopped, .unknown => 1,
    };
}

/// The `net-relay` command: the relay, then the command; the exit code is the command's.
pub fn run(io: Io, args: []const []const u8, err: *Io.Writer) Io.Writer.Error!u8 {
    const parsed = parse(args) orelse {
        try err.writeAll(USAGE);
        return EXIT_USAGE;
    };
    loopback_up();
    var relay: ?Relay = null;
    switch (Relay.open(io, parsed.socket, parsed.ports)) {
        .relay => |opened| relay = opened,
        .failed => |failure| try write_warning(err, failure),
    }
    defer if (relay) |*opened| opened.deinit(io);
    if (relay) |*opened| {
        opened.start(io) catch |start_error| {
            opened.deinit(io);
            relay = null;
            try write_warning(err, .{ .port = 0, .cause = @errorName(start_error) });
        };
    }
    // The warning comes before the command's own output.
    try err.flush();
    return run_command(io, parsed.command, err);
}

const testing = std.testing;

/// A fresh Unix socket path under /tmp: short enough for every system's limit (104 bytes on
/// macOS), which a test folder in the worktree can pass.
fn socket_path(io: Io, buffer: *[48]u8) []const u8 {
    var bytes: [8]u8 = undefined;
    io.random(&bytes);
    return std.mem.print(
        buffer,
        "/tmp/ymir-relay-{s}.sock",
        .{std.fmt.bytesToHex(bytes, .lower)},
    ) catch unreachable;
}

/// Answers each line with `<tag> <line>` on `count` connections, as a stand-in for the proxy.
fn tag_serve(server: *Io.net.Server, io: Io, count: u32) void {
    for (0..count) |_| {
        const stream = server.accept(io) catch return;
        defer stream.close(io);
        var in_buffer: [256]u8 = undefined;
        var out_buffer: [256]u8 = undefined;
        var reader = stream.reader(io, &in_buffer);
        var writer = stream.writer(io, &out_buffer);
        for (0..16) |_| {
            const line = reader.interface.takeDelimiterInclusive('\n') catch break;
            writer.interface.writeAll("proxy ") catch break;
            writer.interface.writeAll(line) catch break;
            writer.interface.flush() catch break;
        }
    }
}

test "sandbox relay: the arguments" {
    const args = parse(
        &.{ "--socket", "/run/p.sock", "--listen", "4100,4101", "--", "/bin/bash", "-s" },
    ).?;
    try testing.expectEqualStrings("/run/p.sock", args.socket);
    try testing.expectEqual(@as(u16, 4100), args.ports[0]);
    try testing.expectEqual(@as(u16, 4101), args.ports[1]);
    try testing.expectEqual(@as(usize, 2), args.command.len);
    try testing.expectEqual(@as(?Args, null), parse(&.{ "--socket", "/s", "--listen", "1,2" }));
    try testing.expectEqual(
        @as(?Args, null),
        parse(&.{ "--socket", "/s", "--listen", "1,2", "--" }),
    );
    try testing.expectEqual(@as(?Args, null), parse(&.{ "--listen", "1,2", "--", "sh" }));
    try testing.expectEqual(
        @as(?Args, null),
        parse(&.{ "--socket", "/s", "--listen", "0,2", "--", "sh" }),
    );
    try testing.expectEqual(
        @as(?Args, null),
        parse(&.{ "--socket", "/s", "--listen", "70000,2", "--", "sh" }),
    );
    try testing.expectEqual(
        @as(?Args, null),
        parse(&.{ "--socket", "/s", "--port", "1,2", "--", "sh" }),
    );
}

test "sandbox relay: both ports forward to the proxy socket" {
    const io = testing.io;
    var path_buffer: [48]u8 = undefined;
    const path = socket_path(io, &path_buffer);
    const address = try UnixAddress.init(path);
    var fake_proxy = try address.listen(io, .{});
    defer fake_proxy.deinit(io);
    // The test owns the file; a failed removal leaves only a stale name in /tmp.
    defer std.Io.Dir.cwd().deleteFile(
        io,
        path,
    ) catch |err| std.log.debug("relay test: remove {s}: {t}", .{ path, err });
    var serving = try io.concurrent(tag_serve, .{ &fake_proxy, io, 2 });
    defer serving.cancel(io);

    var relay = switch (Relay.open(io, path, .{ 0, 0 })) {
        .relay => |opened| opened,
        .failed => return error.TestUnexpectedResult,
    };
    defer relay.deinit(io);
    try relay.start(io);
    for (relay.ports, [_][]const u8{ "GET http://a/ HTTP/1.1\n", "socks\n" }) |port, line| {
        const local = try IpAddress.parseIp4("127.0.0.1", port);
        const stream = try local.connect(io, .{ .mode = .stream });
        defer stream.close(io);
        var in_buffer: [256]u8 = undefined;
        var out_buffer: [256]u8 = undefined;
        var reader = stream.reader(io, &in_buffer);
        var writer = stream.writer(io, &out_buffer);
        try writer.interface.writeAll(line);
        try writer.interface.flush();
        const answer = try reader.interface.takeDelimiterInclusive('\n');
        try testing.expectEqualStrings("proxy ", answer[0..6]);
        try testing.expectEqualStrings(line, answer[6..]);
    }
}

test "sandbox relay: the command's exit code passes through" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try testing.expectEqual(
        @as(u8, 7),
        try run_command(testing.io, &.{ "/bin/sh", "-c", "exit 7" }, &out.writer),
    );
    try testing.expectEqual(
        @as(u8, 0),
        try run_command(testing.io, &.{ "/bin/sh", "-c", "exit 0" }, &out.writer),
    );
    try testing.expectEqual(
        @as(u8, 128 + 15),
        try run_command(testing.io, &.{ "/bin/sh", "-c", "kill -TERM $$" }, &out.writer),
    );
    try testing.expectEqual(@as(usize, 0), out.written().len);
    try testing.expectEqual(
        EXIT_NOT_STARTED,
        try run_command(testing.io, &.{"/nonexistent/ymir-relay-command"}, &out.writer),
    );
    try testing.expect(std.mem.find(u8, out.written(), "did not start") != null);
}

test "sandbox relay: a port that does not open gives the warning; the command still runs" {
    const io = testing.io;
    const busy_address = try IpAddress.parseIp4("127.0.0.1", 0);
    var busy = try busy_address.listen(io, .{});
    defer busy.deinit(io);
    const port = busy.socket.address.getPort();
    var listen_buffer: [16]u8 = undefined;
    const listen = try std.mem.print(&listen_buffer, "{d},{d}", .{ port, port });
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const code = try run(
        io,
        &.{
            "--socket",
            "/tmp/ymir-relay-unused.sock",
            "--listen",
            listen,
            "--",
            "/bin/sh",
            "-c",
            "exit 3",
        },
        &out.writer,
    );
    try testing.expectEqual(@as(u8, 3), code);
    var expected_buffer: [64]u8 = undefined;
    try testing.expect(std.mem.find(
        u8,
        out.written(),
        try std.mem.print(&expected_buffer, "could not open 127.0.0.1:{d} (", .{port}),
    ) != null);
    try testing.expect(std.mem.find(u8, out.written(), "the allowlist network is closed") != null);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.written(), "\n"));
    // A bad usage starts nothing.
    out.clearRetainingCapacity();
    try testing.expectEqual(EXIT_USAGE, try run(io, &.{"--socket"}, &out.writer));
    try testing.expectEqualStrings(USAGE, out.written());
}
