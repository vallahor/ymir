//! Unix domain stream sockets for the loop: listen, accept and connect, all non-blocking and
//! close-on-exec. The path length is checked before any system call: a path longer than
//! `sun_path` (104 bytes on macOS, 108 on Linux, with the closing zero) fails at once
//! instead of leaving a client to wait for a socket that never appears.

const std = @import("std");
const builtin = @import("builtin");
const c = std.c;
const fd_module = @import("fd.zig");
const Fd = fd_module.Fd;

/// The longest path that fits `sun_path` with its closing zero.
pub const PATH_MAX: usize = if (builtin.os.tag == .windows)
    0
else
    @typeInfo(@FieldType(c.sockaddr.un, "path")).array.len - 1;

pub const LISTEN_BACKLOG: c_uint = 128;

pub const PathError = error{ SocketPathEmpty, SocketPathTooLong, SocketPathHasZero };

pub fn check_path(path: []const u8) PathError!void {
    if (path.len == 0) return error.SocketPathEmpty;
    if (path.len > PATH_MAX) return error.SocketPathTooLong;
    if (std.mem.findScalar(u8, path, 0) != null) return error.SocketPathHasZero;
}

fn address(path: []const u8) PathError!c.sockaddr.un {
    try check_path(path);
    var addr: c.sockaddr.un = .{ .path = @splat(0) };
    @memcpy(addr.path[0..path.len], path);
    return addr;
}

fn stream_socket() error{SystemResources}!Fd {
    const fd = try open_stream();
    if (builtin.os.tag.isDarwin()) {
        // A write to a closed peer gives EPIPE instead of killing the process.
        const SO_NOSIGPIPE: c_int = 0x1022;
        const on: c_int = 1;
        _ = c.setsockopt(fd, c.SOL.SOCKET, SO_NOSIGPIPE, std.mem.asBytes(&on), @sizeOf(c_int));
    }
    return fd;
}

fn open_stream() error{SystemResources}!Fd {
    if (builtin.os.tag == .linux) {
        const fd = c.socket(c.AF.UNIX, c.SOCK.STREAM | c.SOCK.CLOEXEC, 0);
        if (fd < 0) return error.SystemResources;
        return fd;
    }
    fd_module.lock_inheritance();
    defer fd_module.unlock_inheritance();
    const fd = c.socket(c.AF.UNIX, c.SOCK.STREAM, 0);
    if (fd < 0) return error.SystemResources;
    errdefer fd_module.close(fd);
    try fd_module.set_cloexec(fd);
    return fd;
}

pub const ListenError = PathError || error{ SystemResources, AddressInUse, AccessDenied };

/// A socket file that already exists gives error.AddressInUse; whether it is stale is the
/// caller's decision.
pub fn listen(path: []const u8) ListenError!Fd {
    const addr = try address(path);
    const fd = try stream_socket();
    errdefer fd_module.close(fd);
    if (c.bind(fd, @ptrCast(&addr), @sizeOf(c.sockaddr.un)) < 0) {
        return switch (c.errno(@as(c_int, -1))) {
            .ADDRINUSE => error.AddressInUse,
            .ACCES, .PERM => error.AccessDenied,
            else => error.SystemResources,
        };
    }
    if (c.listen(fd, LISTEN_BACKLOG) < 0) return error.SystemResources;
    try fd_module.set_nonblock(fd);
    return fd;
}

/// Returns null when no connection waits (the listener is non-blocking).
pub fn accept(listener: Fd) error{SystemResources}!?Fd {
    fd_module.lock_inheritance();
    defer fd_module.unlock_inheritance();
    const fd = if (builtin.os.tag == .linux)
        c.accept4(listener, null, null, c.SOCK.CLOEXEC | c.SOCK.NONBLOCK)
    else
        c.accept(listener, null, null);
    if (fd < 0) {
        return switch (c.errno(fd)) {
            .AGAIN, .INTR, .CONNABORTED => null,
            else => error.SystemResources,
        };
    }
    if (builtin.os.tag != .linux) {
        errdefer fd_module.close(fd);
        try fd_module.set_cloexec(fd);
        try fd_module.set_nonblock(fd);
    }
    return fd;
}

pub const ConnectError = PathError || error{ SystemResources, NotFound, Refused, AccessDenied };

/// Connects, then makes the socket non-blocking. A local connect completes at once or fails.
pub fn connect(path: []const u8) ConnectError!Fd {
    const addr = try address(path);
    const fd = try stream_socket();
    errdefer fd_module.close(fd);
    if (c.connect(fd, @ptrCast(&addr), @sizeOf(c.sockaddr.un)) < 0) {
        return switch (c.errno(@as(c_int, -1))) {
            .NOENT => error.NotFound,
            .CONNREFUSED => error.Refused,
            .ACCES, .PERM => error.AccessDenied,
            else => error.SystemResources,
        };
    }
    try fd_module.set_nonblock(fd);
    return fd;
}

const testing = std.testing;
const Loop = @import("loop.zig");

test "unix socket: a path over sun_path fails before any system call" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const too_long: [PATH_MAX + 1]u8 = @splat('a');
    try testing.expectError(error.SocketPathTooLong, listen(&too_long));
    try testing.expectError(error.SocketPathTooLong, connect(&too_long));
    try testing.expectError(error.SocketPathEmpty, listen(""));
    try testing.expectError(error.SocketPathHasZero, check_path("a\x00b"));
    const just_fits: [PATH_MAX]u8 = @splat('a');
    try check_path(&just_fits);
    if (builtin.os.tag.isDarwin()) try testing.expectEqual(@as(usize, 103), PATH_MAX);
    if (builtin.os.tag == .linux) try testing.expectEqual(@as(usize, 107), PATH_MAX);
}

test "unix socket: listen, connect and accept on the loop" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [128]u8 = undefined;
    const path = try std.mem.print(&path_buffer, ".zig-cache/tmp/{s}/s.sock", .{tmp.sub_path});

    var fake: @import("../clock.zig").FakeClock = .{};
    var loop = try Loop.init(testing.allocator, testing.io, fake.clock(), .{});
    defer loop.deinit();

    const listener = try listen(path);
    defer fd_module.close(listener);
    try testing.expectError(error.AddressInUse, listen(path));
    try testing.expectEqual(@as(?Fd, null), try accept(listener));
    try loop.watch_fd(listener, .{ .read = true }, 1);

    const client = try connect(path);
    defer fd_module.close(client);
    var events: [4]Loop.Event = undefined;
    const ready = try loop.wait(&events, std.time.ns_per_s);
    try testing.expectEqual(@as(usize, 1), ready.len);
    try testing.expectEqual(@as(Loop.Token, 1), ready[0].token);
    const server = (try accept(listener)).?;
    defer fd_module.close(server);

    try loop.watch_fd(server, .{ .read = true }, 2);
    try testing.expectEqual(@as(isize, 5), c.write(client, "hello", 5));
    const readable = try loop.wait(&events, std.time.ns_per_s);
    try testing.expectEqual(@as(Loop.Token, 2), readable[0].token);
    var buffer: [16]u8 = undefined;
    const got = c.read(server, &buffer, buffer.len);
    try testing.expectEqualStrings("hello", buffer[0..@intCast(got)]);
    try loop.unwatch_fd(server);
    try loop.unwatch_fd(listener);
    try testing.expectError(error.NotFound, connect(".zig-cache/tmp/no-such.sock"));
}
