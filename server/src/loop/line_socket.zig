//! A client connection that sends and receives whole lines over the local transport of the
//! host: a Unix domain socket on POSIX (`unix_socket.zig`), a named pipe on Windows
//! (`named_pipe.zig`). The script library's `sock` uses it. Calls block the calling thread with
//! a timeout; there is no loop. A line is at most `line_max` bytes without its newline.

const std = @import("std");
const builtin = @import("builtin");
const c = std.c;
const frame = @import("../wire/frame.zig");
const fd_module = @import("fd.zig");
const unix_socket = @import("unix_socket.zig");
const named_pipe = @import("named_pipe.zig");
const win32 = @import("win32.zig");

const is_windows = builtin.os.tag == .windows;

/// The longest line: the wire's message limit.
pub const LINE_BYTES_MAX: u32 = frame.MESSAGE_BYTES_MAX;
/// The longest wait of one `recv`.
pub const TIMEOUT_MS_MAX: u32 = 3_600_000;
/// The longest wait for the peer to take a sent line.
pub const SEND_TIMEOUT_MS: u32 = 10_000;
/// The bytes read at a time.
const CHUNK_BYTES: u32 = 64 * 1024;

pub const Handle = if (is_windows) win32.HANDLE else fd_module.Fd;

pub const ConnectError = error{ NameTooLong, NotFound, Refused, AccessDenied, Busy, OtherUser, SystemResources };
pub const Error = error{ LineTooLong, Timeout, Closed, IoFailed, OutOfMemory };

pub const LineSocket = struct {
    handle: Handle,
    /// Bytes read and not yet returned; the line `recv` returned last is at its start.
    buffer: std.ArrayList(u8) = .empty,
    /// The length of the line `recv` returned last, with its newline: dropped by the next call.
    consumed: usize = 0,
    /// The peer closed its end.
    ended: bool = false,
    line_max: u32 = LINE_BYTES_MAX,

    /// `path` is the socket file on POSIX and the pipe name (`\\.\pipe\...`) on Windows.
    pub fn connect(path: []const u8) ConnectError!LineSocket {
        if (is_windows) {
            var name: named_pipe.Name = .{};
            if (path.len > named_pipe.NAME_MAX) return error.NameTooLong;
            const length = std.unicode.utf8ToUtf16Le(name.buffer[0..named_pipe.NAME_MAX], path) catch return error.NotFound;
            name.buffer[length] = 0;
            name.len = @intCast(length);
            const handle = named_pipe.connect(name.slice()) catch |err| return switch (err) {
                error.NotFound => error.NotFound,
                error.Busy => error.Busy,
                error.OtherUser => error.OtherUser,
                error.NameTooLong => error.NameTooLong,
                error.SystemResources, error.PipeNameTaken => error.SystemResources,
            };
            return .{ .handle = handle };
        }
        const fd = unix_socket.connect(path) catch |err| return switch (err) {
            error.SocketPathTooLong => error.NameTooLong,
            error.SocketPathEmpty, error.SocketPathHasZero, error.NotFound => error.NotFound,
            error.Refused => error.Refused,
            error.AccessDenied => error.AccessDenied,
            error.SystemResources => error.SystemResources,
        };
        return .{ .handle = fd };
    }

    pub fn close(socket: *LineSocket, gpa: std.mem.Allocator) void {
        if (is_windows) named_pipe.close(socket.handle) else fd_module.close(socket.handle);
        socket.buffer.deinit(gpa);
        socket.* = undefined;
    }

    /// Sends `line` and a newline. Fails after SEND_TIMEOUT_MS when the peer takes nothing.
    pub fn send(socket: *LineSocket, gpa: std.mem.Allocator, io: std.Io, line: []const u8) Error!void {
        if (line.len > socket.line_max) return error.LineTooLong;
        const bytes = try gpa.alloc(u8, line.len + 1);
        defer gpa.free(bytes);
        @memcpy(bytes[0..line.len], line);
        bytes[line.len] = '\n';
        const deadline = deadline_of(io, SEND_TIMEOUT_MS);
        var done: usize = 0;
        // Each pass writes at least one byte or waits; the deadline ends the waits.
        var rounds: usize = 0;
        while (done < bytes.len and rounds <= bytes.len + SEND_TIMEOUT_MS) : (rounds += 1) {
            const left = remaining_ms(io, deadline) orelse return error.Timeout;
            done += try write_some(socket.handle, bytes[done..], left);
        }
        if (done < bytes.len) return error.Timeout;
    }

    /// The next line without its newline, valid until the next call; null when no whole line
    /// came within `timeout_ms` or the peer closed its end. A partial line stays for the next call.
    pub fn recv(socket: *LineSocket, gpa: std.mem.Allocator, io: std.Io, timeout_ms: u32) Error!?[]const u8 {
        std.debug.assert(timeout_ms <= TIMEOUT_MS_MAX);
        if (socket.consumed > 0) {
            const rest = socket.buffer.items.len - socket.consumed;
            std.mem.copyForwards(u8, socket.buffer.items[0..rest], socket.buffer.items[socket.consumed..]);
            socket.buffer.shrinkRetainingCapacity(rest);
            socket.consumed = 0;
        }
        const deadline = deadline_of(io, timeout_ms);
        var scanned: usize = 0;
        // Each pass reads at least one byte, or waits and ends at the deadline or the end.
        var rounds: u64 = 0;
        while (rounds <= @as(u64, socket.line_max) + TIMEOUT_MS_MAX) : (rounds += 1) {
            const items = socket.buffer.items;
            if (std.mem.findScalar(u8, items[scanned..], '\n')) |offset| {
                const end = scanned + offset;
                if (end > socket.line_max) return error.LineTooLong;
                socket.consumed = end + 1;
                return items[0..end];
            }
            scanned = items.len;
            if (items.len > socket.line_max) return error.LineTooLong;
            if (socket.ended) return null;
            const left = remaining_ms(io, deadline) orelse return null;
            try socket.buffer.ensureUnusedCapacity(gpa, CHUNK_BYTES);
            const room = socket.buffer.unusedCapacitySlice();
            const got = read_some(socket.handle, room[0..@min(room.len, CHUNK_BYTES)], left) catch |err| switch (err) {
                error.Closed => {
                    socket.ended = true;
                    continue;
                },
                else => return err,
            };
            socket.buffer.items.len += got;
        }
        return null;
    }
};

fn deadline_of(io: std.Io, timeout_ms: u32) std.Io.Timestamp {
    return std.Io.Timestamp.now(io, .awake).addDuration(.fromMilliseconds(timeout_ms));
}

/// The milliseconds left before `deadline`, or null when it passed.
fn remaining_ms(io: std.Io, deadline: std.Io.Timestamp) ?u32 {
    const left = std.Io.Timestamp.now(io, .awake).durationTo(deadline).toMilliseconds();
    if (left <= 0) return null;
    return @intCast(@min(left, TIMEOUT_MS_MAX));
}

/// Reads what is there, waiting at most `timeout_ms`: 0 bytes after the timeout.
fn read_some(handle: Handle, out: []u8, timeout_ms: u32) error{ Closed, IoFailed }!usize {
    if (is_windows) return windows_io(.read, handle, out.ptr, out.len, timeout_ms);
    var poll_fd = [1]c.pollfd{.{ .fd = handle, .events = c.POLL.IN, .revents = 0 }};
    const ready = c.poll(&poll_fd, 1, @intCast(timeout_ms));
    if (ready < 0) return if (c.errno(ready) == .INTR) 0 else error.IoFailed;
    if (ready == 0) return 0;
    const n = c.read(handle, out.ptr, out.len);
    if (n == 0) return error.Closed;
    if (n < 0) return switch (c.errno(n)) {
        .AGAIN, .INTR => 0,
        .CONNRESET, .PIPE => error.Closed,
        else => error.IoFailed,
    };
    return @intCast(n);
}

/// Writes what the peer takes, waiting at most `timeout_ms`: 0 bytes after the timeout.
fn write_some(handle: Handle, bytes: []const u8, timeout_ms: u32) error{ Closed, IoFailed }!usize {
    if (is_windows) return windows_io(.write, handle, @constCast(bytes.ptr), bytes.len, timeout_ms);
    var poll_fd = [1]c.pollfd{.{ .fd = handle, .events = c.POLL.OUT, .revents = 0 }};
    const ready = c.poll(&poll_fd, 1, @intCast(timeout_ms));
    if (ready < 0) return if (c.errno(ready) == .INTR) 0 else error.IoFailed;
    if (ready == 0) return 0;
    // Linux: a write to a closed peer gives EPIPE instead of SIGPIPE (macOS sets SO_NOSIGPIPE).
    const flags: u32 = if (builtin.os.tag == .linux) c.MSG.NOSIGNAL else 0;
    const n = c.send(handle, bytes.ptr, bytes.len, flags);
    if (n < 0) return switch (c.errno(n)) {
        .AGAIN, .INTR => 0,
        .PIPE, .CONNRESET => error.Closed,
        else => error.IoFailed,
    };
    return @intCast(n);
}

/// One overlapped read or write on the pipe, waited for at most `timeout_ms`, then cancelled:
/// the bytes moved before the cancel count.
fn windows_io(comptime direction: enum { read, write }, handle: Handle, ptr: [*]u8, len: usize, timeout_ms: u32) error{ Closed, IoFailed }!usize {
    if (!is_windows) unreachable;
    var overlapped: win32.OVERLAPPED = .{};
    const size: win32.DWORD = @intCast(@min(len, CHUNK_BYTES));
    const started = switch (direction) {
        .read => win32.ReadFile(handle, ptr, size, null, &overlapped),
        .write => win32.WriteFile(handle, ptr, size, null, &overlapped),
    };
    if (started == 0) {
        switch (win32.GetLastError()) {
            win32.ERROR_IO_PENDING => {},
            win32.ERROR_BROKEN_PIPE, win32.ERROR_HANDLE_EOF, win32.ERROR_NO_DATA => return error.Closed,
            else => return error.IoFailed,
        }
        if (win32.WaitForSingleObject(handle, timeout_ms) == win32.WAIT_TIMEOUT) {
            _ = win32.CancelIoEx(handle, &overlapped);
        }
    }
    var moved: win32.DWORD = 0;
    if (win32.GetOverlappedResult(handle, &overlapped, &moved, 1) == 0) {
        return switch (win32.GetLastError()) {
            win32.ERROR_OPERATION_ABORTED => moved,
            win32.ERROR_BROKEN_PIPE, win32.ERROR_HANDLE_EOF, win32.ERROR_NO_DATA => error.Closed,
            else => error.IoFailed,
        };
    }
    if (direction == .read and moved == 0) return error.Closed;
    return moved;
}

const testing = std.testing;

fn write_all(fd: fd_module.Fd, bytes: []const u8) !void {
    var done: usize = 0;
    var rounds: u32 = 0;
    while (done < bytes.len and rounds < 1000) : (rounds += 1) {
        const n = c.write(fd, bytes[done..].ptr, bytes.len - done);
        if (n > 0) done += @intCast(n) else _ = c.poll(undefined, 0, 1);
    }
    if (done < bytes.len) return error.Timeout;
}

test "line socket: lines, a timeout, a partial line, the line limit and the end" {
    if (is_windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var random: [4]u8 = undefined;
    io.random(&random);
    var path_buffer: [64]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, "/tmp/yls_{x:0>8}.sock", .{std.mem.readInt(u32, &random, .little)});
    const listener = try unix_socket.listen(path);
    defer {
        fd_module.close(listener);
        std.Io.Dir.cwd().deleteFile(io, path) catch |err| std.log.debug("line socket test: {t}", .{err});
    }

    var socket = try LineSocket.connect(path);
    defer socket.close(gpa);
    socket.line_max = 8;
    var poll_fd = [1]c.pollfd{.{ .fd = listener, .events = c.POLL.IN, .revents = 0 }};
    try testing.expectEqual(@as(c_int, 1), c.poll(&poll_fd, 1, 5000));
    const server = (try unix_socket.accept(listener)).?;
    var server_open = true;
    defer if (server_open) fd_module.close(server);

    try socket.send(gpa, io, "ping");
    var read_buffer: [16]u8 = undefined;
    poll_fd[0] = .{ .fd = server, .events = c.POLL.IN, .revents = 0 };
    try testing.expectEqual(@as(c_int, 1), c.poll(&poll_fd, 1, 5000));
    const got = c.read(server, &read_buffer, read_buffer.len);
    try testing.expectEqualStrings("ping\n", read_buffer[0..@intCast(got)]);
    try testing.expectError(error.LineTooLong, socket.send(gpa, io, "123456789"));

    try write_all(server, "one\ntwo\npar");
    try testing.expectEqualStrings("one", (try socket.recv(gpa, io, 2000)).?);
    try testing.expectEqualStrings("two", (try socket.recv(gpa, io, 2000)).?);
    // A partial line: null at the timeout, and the bytes stay.
    try testing.expectEqual(@as(?[]const u8, null), try socket.recv(gpa, io, 20));
    try write_all(server, "t\n");
    try testing.expectEqualStrings("part", (try socket.recv(gpa, io, 2000)).?);
    try write_all(server, "123456789\n");
    try testing.expectError(error.LineTooLong, socket.recv(gpa, io, 2000));

    fd_module.close(server);
    server_open = false;
    socket.buffer.clearRetainingCapacity();
    try testing.expectEqual(@as(?[]const u8, null), try socket.recv(gpa, io, 2000));
    try testing.expect(socket.ended);
    try testing.expectError(error.NotFound, LineSocket.connect("/tmp/ymir-no-such.sock"));
}
