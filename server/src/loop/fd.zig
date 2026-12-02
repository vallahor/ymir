//! Small POSIX fd helpers that the loop transports and the child process wrapper share.

const std = @import("std");
const builtin = @import("builtin");
const c = std.c;

pub const Fd = c.fd_t;
/// The value of a slot without a file: -1, or the invalid handle on Windows (fd_t is a HANDLE).
pub const FD_NONE: Fd = if (builtin.os.tag == .windows)
    std.os.windows.INVALID_HANDLE_VALUE
else
    -1;

pub fn set_cloexec(fd: Fd) error{SystemResources}!void {
    if (c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC)) < 0) return error.SystemResources;
}

pub fn set_nonblock(fd: Fd) error{SystemResources}!void {
    const flags = c.fcntl(fd, c.F.GETFL);
    if (flags < 0) return error.SystemResources;
    const nonblock: c_int = @bitCast(@as(u32, @bitCast(c.O{ .NONBLOCK = true })));
    if (c.fcntl(fd, c.F.SETFL, flags | nonblock) < 0) return error.SystemResources;
}

// Where fd creation cannot set close-on-exec, exclude our forks until both flags are set.
// Keep the lock across only fd creation and fcntl, or fork itself, not the exec report read.
var inheritance_mutex: c.pthread_mutex_t = c.PTHREAD_MUTEX_INITIALIZER;

pub fn lock_inheritance() void {
    if (builtin.os.tag == .linux) return;
    if (c.pthread_mutex_lock(&inheritance_mutex) != .SUCCESS) unreachable;
}

pub fn unlock_inheritance() void {
    if (builtin.os.tag == .linux) return;
    if (c.pthread_mutex_unlock(&inheritance_mutex) != .SUCCESS) unreachable;
}

pub fn fork() c.pid_t {
    lock_inheritance();
    const pid = c.fork();
    if (pid != 0) unlock_inheritance();
    // The child never uses the mutex. It only prepares the streams and execs or exits.
    return pid;
}

/// A pipe with close-on-exec on both ends.
pub fn pipe_cloexec() error{SystemResources}![2]Fd {
    var fds: [2]Fd = undefined;
    if (builtin.os.tag == .linux) {
        const flags: u32 = @bitCast(c.O{ .CLOEXEC = true });
        if (c.pipe2(&fds, @bitCast(flags)) < 0) return error.SystemResources;
        return fds;
    }
    lock_inheritance();
    defer unlock_inheritance();
    if (c.pipe(&fds) < 0) return error.SystemResources;
    errdefer close_pair(fds);
    try set_cloexec(fds[0]);
    try set_cloexec(fds[1]);
    return fds;
}

pub fn stream_pair() error{SystemResources}![2]Fd {
    var pair: [2]Fd = undefined;
    if (builtin.os.tag == .linux) {
        if (c.socketpair(c.AF.UNIX, c.SOCK.STREAM | c.SOCK.CLOEXEC, 0, &pair) < 0)
            return error.SystemResources;
        return pair;
    }
    lock_inheritance();
    defer unlock_inheritance();
    if (c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &pair) < 0) return error.SystemResources;
    errdefer close_pair(pair);
    try set_cloexec(pair[0]);
    try set_cloexec(pair[1]);
    return pair;
}

pub fn close(fd: Fd) void {
    _ = c.close(fd);
}

pub fn close_pair(fds: [2]Fd) void {
    _ = c.close(fds[0]);
    _ = c.close(fds[1]);
}

test "loop fd: a slot without a file is -1 off Windows and the invalid handle on Windows" {
    // no reference test: `git grep -n FD_NONE a0301b53d` finds none; the value is the one
    // the slots held before (`-1`) and the one Windows calls invalid.
    if (builtin.os.tag == .windows) {
        try std.testing.expectEqual(std.os.windows.INVALID_HANDLE_VALUE, FD_NONE);
    } else {
        try std.testing.expectEqual(@as(Fd, -1), FD_NONE);
    }
}
