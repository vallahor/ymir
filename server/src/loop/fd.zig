//! Small POSIX fd helpers that the loop transports and the child process wrapper share.

const std = @import("std");
const builtin = @import("builtin");
const c = std.c;

pub const Fd = c.fd_t;

pub fn set_cloexec(fd: Fd) error{SystemResources}!void {
    if (c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC)) < 0) return error.SystemResources;
}

pub fn set_nonblock(fd: Fd) error{SystemResources}!void {
    const flags = c.fcntl(fd, c.F.GETFL);
    if (flags < 0) return error.SystemResources;
    const nonblock: c_int = @bitCast(@as(u32, @bitCast(c.O{ .NONBLOCK = true })));
    if (c.fcntl(fd, c.F.SETFL, flags | nonblock) < 0) return error.SystemResources;
}

/// A pipe with close-on-exec on both ends. Linux sets the flag atomically; macOS has no
/// pipe2, so another thread that forks between the two calls can inherit the ends until its
/// exec closes them.
pub fn pipe_cloexec() error{SystemResources}![2]Fd {
    var fds: [2]Fd = undefined;
    if (builtin.os.tag == .linux) {
        const flags: u32 = @bitCast(c.O{ .CLOEXEC = true });
        if (c.pipe2(&fds, @bitCast(flags)) < 0) return error.SystemResources;
        return fds;
    }
    if (c.pipe(&fds) < 0) return error.SystemResources;
    errdefer close_pair(fds);
    try set_cloexec(fds[0]);
    try set_cloexec(fds[1]);
    return fds;
}

pub fn close(fd: Fd) void {
    _ = c.close(fd);
}

pub fn close_pair(fds: [2]Fd) void {
    _ = c.close(fds[0]);
    _ = c.close(fds[1]);
}
