//! A handle that a frame loop waits on next to its own handles: it is ready while the link has
//! lines for the frame or has closed. POSIX: a nonblocking pipe that holds one byte while set.
//! Windows: a manual-reset event. The link thread sets it; the frame thread clears it under the
//! link's lock when it takes the last line. Linux calls the kernel (the client links no
//! libc there); the other POSIX systems link libc always.

const std = @import("std");
const builtin = @import("builtin");

const Wake = @This();
const c = std.c;
const windows = std.os.windows;
const is_windows = builtin.os.tag == .windows;
const is_linux = builtin.os.tag == .linux;
const linux = std.os.linux;

/// POSIX: the read end and the write end of the pipe. Windows: the event in `read`.
read: Handle,
write: Handle,

const Handle = if (is_windows) windows.HANDLE else c.fd_t;

pub const InitError = error{SystemResources};

/// Reads of one byte that a clear does before the pipe is empty: a set writes at most one.
const DRAIN_READS_MAX = 64;

pub fn init() InitError!Wake {
    if (is_windows) {
        const event = CreateEventW(null, 1, 0, null) orelse return error.SystemResources;
        return .{ .read = event, .write = event };
    }
    var fds: [2]c.fd_t = undefined;
    if (is_linux) {
        const flags: linux.O = .{ .NONBLOCK = true, .CLOEXEC = true };
        if (linux.errno(linux.pipe2(&fds, flags)) != .SUCCESS) return error.SystemResources;
        return .{ .read = fds[0], .write = fds[1] };
    }
    if (c.pipe(&fds) != 0) return error.SystemResources;
    errdefer for (fds) |end| {
        _ = c.close(end);
    };
    for (fds) |end| try set_descriptor_flags(end);
    return .{ .read = fds[0], .write = fds[1] };
}

pub fn deinit(wake: *Wake) void {
    if (is_windows) {
        _ = CloseHandle(wake.read);
    } else if (is_linux) {
        _ = linux.close(wake.read);
        _ = linux.close(wake.write);
    } else {
        _ = c.close(wake.read);
        _ = c.close(wake.write);
    }
    wake.* = undefined;
}

/// The handle as 32 bits for a wait on more than one handle (`Client.wait_handle`).
pub fn handle(wake: *const Wake) u32 {
    if (is_windows) return @truncate(@intFromPtr(wake.read));
    return @intCast(wake.read);
}

/// Makes the handle ready. Called once per change from not ready to ready.
pub fn set(wake: *const Wake) void {
    if (is_windows) {
        _ = SetEvent(wake.write);
        return;
    }
    const byte = [1]u8{1};
    // A full pipe is a pipe that is ready already: the write may fail with no harm.
    if (is_linux) {
        _ = linux.write(wake.write, &byte, 1);
    } else {
        _ = c.write(wake.write, &byte, 1);
    }
}

/// Makes the handle not ready.
pub fn clear(wake: *const Wake) void {
    if (is_windows) {
        _ = ResetEvent(wake.read);
        return;
    }
    var bytes: [16]u8 = undefined;
    for (0..DRAIN_READS_MAX) |_| {
        const count = std.posix.read(wake.read, &bytes) catch return;
        if (count == 0) return;
    }
}

/// Waits until the handle `bits` (from `handle`) is ready, at most `timeout_ms`; false at the
/// timeout. A frame loop's helper thread calls it with no client.
pub fn wait_ready(bits: u32, timeout_ms: u32) error{SystemResources}!bool {
    if (is_windows) {
        const event: windows.HANDLE = @ptrFromInt(bits);
        return switch (WaitForSingleObject(event, timeout_ms)) {
            WAIT_OBJECT_0 => true,
            WAIT_TIMEOUT => false,
            else => error.SystemResources,
        };
    }
    var fds = [1]std.posix.pollfd{.{
        .fd = @intCast(bits),
        .events = std.posix.POLL.IN,
        .revents = 0,
    }};
    const timeout: i32 = @intCast(@min(timeout_ms, std.math.maxInt(i32)));
    const ready = std.posix.poll(&fds, timeout) catch return error.SystemResources;
    return ready > 0;
}

fn set_descriptor_flags(fd: c.fd_t) InitError!void {
    const status = c.fcntl(fd, c.F.GETFL);
    if (status < 0) return error.SystemResources;
    const nonblock: c_int = @bitCast(@as(u32, @bitCast(c.O{ .NONBLOCK = true })));
    if (c.fcntl(fd, c.F.SETFL, status | nonblock) != 0) return error.SystemResources;
    if (c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC)) != 0) return error.SystemResources;
}

const WAIT_OBJECT_0: u32 = 0;
const WAIT_TIMEOUT: u32 = 258;

extern "kernel32" fn CreateEventW(
    lpEventAttributes: ?*anyopaque,
    bManualReset: c_int,
    bInitialState: c_int,
    lpName: ?[*:0]const u16,
) callconv(.winapi) ?windows.HANDLE;
extern "kernel32" fn SetEvent(hEvent: windows.HANDLE) callconv(.winapi) c_int;
extern "kernel32" fn ResetEvent(hEvent: windows.HANDLE) callconv(.winapi) c_int;
extern "kernel32" fn CloseHandle(hObject: windows.HANDLE) callconv(.winapi) c_int;
extern "kernel32" fn WaitForSingleObject(
    hHandle: windows.HANDLE,
    dwMilliseconds: u32,
) callconv(.winapi) u32;

test "wake: set makes the handle ready, clear makes it not ready" {
    var wake: Wake = try .init();
    defer wake.deinit();
    try std.testing.expect(!try wait_ready(wake.handle(), 0));
    wake.set();
    wake.set();
    try std.testing.expect(try wait_ready(wake.handle(), 0));
    wake.clear();
    try std.testing.expect(!try wait_ready(wake.handle(), 0));
}
