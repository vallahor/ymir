//! The epoll backend (Linux): fd readiness, process exit through a pidfd (Linux 5.3 or
//! later) and an eventfd that wakes the wait from another thread.

const std = @import("std");
const c = std.c;
const linux = std.os.linux;
const event = @import("event.zig");
const Event = event.Event;
const Token = event.Token;

const BATCH_MAX = 64;
/// The top two bits of the epoll data say what the entry is; the rest is the token.
const KIND_SHIFT = 62;
const KIND_FD: u64 = 0;
const KIND_PROCESS: u64 = 1;
const KIND_WAKE: u64 = 3;
const TOKEN_MASK: u64 = (1 << KIND_SHIFT) - 1;

pub const ProcessWatch = struct { pidfd: c.fd_t };

pub const Backend = struct {
    epfd: c.fd_t,
    wake_fd: c.fd_t,

    pub fn init(gpa: std.mem.Allocator) error{ SystemResources, OutOfMemory }!Backend {
        _ = gpa;
        const epfd = c.epoll_create1(linux.EPOLL.CLOEXEC);
        if (epfd < 0) return error.SystemResources;
        errdefer _ = c.close(epfd);
        const wake_fd = c.eventfd(0, linux.EFD.CLOEXEC | linux.EFD.NONBLOCK);
        if (wake_fd < 0) return error.SystemResources;
        errdefer _ = c.close(wake_fd);
        var ev: linux.epoll_event = .{
            .events = linux.EPOLL.IN,
            .data = .{ .u64 = KIND_WAKE << KIND_SHIFT },
        };
        if (c.epoll_ctl(epfd, linux.EPOLL.CTL_ADD, wake_fd, &ev) < 0) return error.SystemResources;
        return .{ .epfd = epfd, .wake_fd = wake_fd };
    }

    pub fn deinit(self: *Backend) void {
        _ = c.close(self.wake_fd);
        _ = c.close(self.epfd);
        self.* = undefined;
    }

    /// Thread-safe.
    pub fn wake(self: *const Backend) void {
        const one: u64 = 1;
        // EAGAIN means the counter is already set: the loop wakes anyway.
        _ = c.write(self.wake_fd, std.mem.asBytes(&one), @sizeOf(u64));
    }

    pub fn watch_fd(
        self: *Backend,
        fd: c.fd_t,
        interest: event.Interest,
        token: Token,
    ) error{SystemResources}!void {
        var mask: u32 = 0;
        if (interest.read) mask |= linux.EPOLL.IN | linux.EPOLL.RDHUP;
        if (interest.write) mask |= linux.EPOLL.OUT;
        var ev: linux.epoll_event = .{ .events = mask, .data = .{ .u64 = token & TOKEN_MASK } };
        if (c.epoll_ctl(self.epfd, linux.EPOLL.CTL_MOD, fd, &ev) == 0) return;
        if (c.epoll_ctl(self.epfd, linux.EPOLL.CTL_ADD, fd, &ev) < 0) return error.SystemResources;
    }

    pub fn unwatch_fd(self: *Backend, fd: c.fd_t) void {
        _ = c.epoll_ctl(self.epfd, linux.EPOLL.CTL_DEL, fd, null);
    }

    pub fn watch_process(
        self: *Backend,
        pid: c.pid_t,
        token: Token,
    ) error{ SystemResources, ProcessGone }!ProcessWatch {
        const rc = linux.pidfd_open(pid, 0);
        switch (linux.errno(rc)) {
            .SUCCESS => {},
            .SRCH => return error.ProcessGone,
            else => return error.SystemResources,
        }
        const pidfd: c.fd_t = @intCast(rc);
        errdefer _ = c.close(pidfd);
        _ = c.fcntl(pidfd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
        var ev: linux.epoll_event = .{
            .events = linux.EPOLL.IN,
            .data = .{ .u64 = (KIND_PROCESS << KIND_SHIFT) | (token & TOKEN_MASK) },
        };
        if (c.epoll_ctl(self.epfd, linux.EPOLL.CTL_ADD, pidfd, &ev) < 0) return error.SystemResources;
        return .{ .pidfd = pidfd };
    }

    pub fn unwatch_process(self: *Backend, watch: ProcessWatch) void {
        _ = c.epoll_ctl(self.epfd, linux.EPOLL.CTL_DEL, watch.pidfd, null);
        _ = c.close(watch.pidfd);
    }

    pub fn poll(
        self: *Backend,
        out: []Event,
        timeout_ns: ?u64,
        woken: *bool,
    ) error{SystemResources}!usize {
        var raw: [BATCH_MAX]linux.epoll_event = undefined;
        // One fd can give two events (read and write): ask for at most half of `out`.
        const want = @min(@max(out.len / 2, 1), BATCH_MAX);
        const timeout_ms: c_int = if (timeout_ns) |ns| timeout_round_up_ms(ns) else -1;
        const rc = c.epoll_wait(self.epfd, &raw, @intCast(want), timeout_ms);
        if (rc < 0) {
            return switch (c.errno(rc)) {
                .INTR => 0,
                else => error.SystemResources,
            };
        }
        var count: usize = 0;
        for (raw[0..@intCast(rc)]) |ev| {
            const data = ev.data.u64;
            const token = data & TOKEN_MASK;
            switch (data >> KIND_SHIFT) {
                KIND_WAKE => {
                    var value: u64 = 0;
                    _ = c.read(self.wake_fd, std.mem.asBytes(&value), @sizeOf(u64));
                    woken.* = true;
                },
                KIND_PROCESS => {
                    out[count] = .{ .token = token, .kind = .process_exit };
                    count += 1;
                },
                else => {
                    const readable = linux.EPOLL.IN | linux.EPOLL.RDHUP | linux.EPOLL.HUP |
                        linux.EPOLL.ERR;
                    if (ev.events & readable != 0) {
                        out[count] = .{ .token = token, .kind = .readable };
                        count += 1;
                    }
                    if (ev.events & linux.EPOLL.OUT != 0 and count < out.len) {
                        out[count] = .{ .token = token, .kind = .writable };
                        count += 1;
                    }
                },
            }
        }
        return count;
    }
};

/// Rounds up, so a wait never ends before the deadline and the loop does not spin.
fn timeout_round_up_ms(ns: u64) c_int {
    const ms = std.math.divCeil(u64, ns, std.time.ns_per_ms) catch unreachable;
    return @intCast(@min(ms, std.math.maxInt(c_int)));
}
