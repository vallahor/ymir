//! The kqueue backend (macOS and the BSDs): fd readiness, process exit and a user event that
//! wakes the wait from another thread.

const std = @import("std");
const c = std.c;
const event = @import("event.zig");
const Event = event.Event;
const Token = event.Token;

const WAKE_IDENT: usize = 0;
const BATCH_MAX = 64;

pub const ProcessWatch = struct { pid: c.pid_t };

pub const Backend = struct {
    kq: c.fd_t,

    pub fn init(gpa: std.mem.Allocator) error{ SystemResources, OutOfMemory }!Backend {
        _ = gpa;
        const kq = c.kqueue();
        if (kq < 0) return error.SystemResources;
        errdefer _ = c.close(kq);
        _ = c.fcntl(kq, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
        const change: c.Kevent = .{
            .ident = WAKE_IDENT,
            .filter = c.EVFILT.USER,
            .flags = c.EV.ADD | c.EV.CLEAR,
            .fflags = 0,
            .data = 0,
            .udata = 0,
        };
        try apply(kq, &.{change});
        return .{ .kq = kq };
    }

    pub fn deinit(self: *Backend) void {
        _ = c.close(self.kq);
        self.* = undefined;
    }

    /// Thread-safe.
    pub fn wake(self: *const Backend) void {
        const change: c.Kevent = .{
            .ident = WAKE_IDENT,
            .filter = c.EVFILT.USER,
            .flags = 0,
            .fflags = c.NOTE.TRIGGER,
            .data = 0,
            .udata = 0,
        };
        // A failed trigger means the kqueue is gone; the owner is shutting down.
        apply(self.kq, &.{change}) catch |err| switch (err) {
            error.SystemResources => {},
        };
    }

    pub fn watch_fd(
        self: *Backend,
        fd: c.fd_t,
        interest: event.Interest,
        token: Token,
    ) error{SystemResources}!void {
        var changes: [2]c.Kevent = undefined;
        changes[0] = fd_change(fd, c.EVFILT.READ, if (interest.read) c.EV.ADD else c.EV.DELETE, token);
        changes[1] = fd_change(fd, c.EVFILT.WRITE, if (interest.write) c.EV.ADD else c.EV.DELETE, token);
        // A DELETE of a filter that was never added fails with ENOENT: apply one at a time.
        for (changes) |change| {
            apply(self.kq, &.{change}) catch |err| {
                if (change.flags & c.EV.DELETE == 0) return err;
            };
        }
    }

    pub fn unwatch_fd(self: *Backend, fd: c.fd_t) void {
        // A filter that was never added fails with ENOENT; a closed fd has no filters left.
        for ([_]i16{ c.EVFILT.READ, c.EVFILT.WRITE }) |filter| {
            apply(self.kq, &.{fd_change(fd, filter, c.EV.DELETE, 0)}) catch |err| switch (err) {
                error.SystemResources => {},
            };
        }
    }

    /// error.ProcessGone: the process was already reaped or never existed.
    pub fn watch_process(
        self: *Backend,
        pid: c.pid_t,
        token: Token,
    ) error{ SystemResources, ProcessGone }!ProcessWatch {
        const change: c.Kevent = .{
            .ident = @intCast(pid),
            .filter = c.EVFILT.PROC,
            .flags = c.EV.ADD | c.EV.ONESHOT,
            .fflags = c.NOTE.EXIT,
            .data = 0,
            .udata = token,
        };
        var out: [1]c.Kevent = undefined;
        const rc = c.kevent(self.kq, (&change)[0..1], 1, &out, 0, null);
        if (rc < 0) {
            return switch (c.errno(rc)) {
                .SRCH => error.ProcessGone,
                else => error.SystemResources,
            };
        }
        return .{ .pid = pid };
    }

    pub fn unwatch_process(self: *Backend, watch: ProcessWatch) void {
        const change: c.Kevent = .{
            .ident = @intCast(watch.pid),
            .filter = c.EVFILT.PROC,
            .flags = c.EV.DELETE,
            .fflags = 0,
            .data = 0,
            .udata = 0,
        };
        // ENOENT after the one-shot exit event fired is expected.
        apply(self.kq, &.{change}) catch |err| switch (err) {
            error.SystemResources => {},
        };
    }

    /// Waits for kernel events. `timeout_ns` null waits until an event or a wake.
    /// Returns the number of events written; `woken` reports a wake.
    pub fn poll(
        self: *Backend,
        out: []Event,
        timeout_ns: ?u64,
        woken: *bool,
    ) error{SystemResources}!usize {
        var raw: [BATCH_MAX]c.Kevent = undefined;
        const want = @min(out.len, BATCH_MAX);
        var timespec: c.timespec = undefined;
        var timeout_ptr: ?*const c.timespec = null;
        if (timeout_ns) |ns| {
            timespec = .{
                .sec = @intCast(ns / std.time.ns_per_s),
                .nsec = @intCast(ns % std.time.ns_per_s),
            };
            timeout_ptr = &timespec;
        }
        const rc = c.kevent(self.kq, &raw, 0, &raw, @intCast(want), timeout_ptr);
        if (rc < 0) {
            return switch (c.errno(rc)) {
                .INTR => 0,
                else => error.SystemResources,
            };
        }
        var count: usize = 0;
        for (raw[0..@intCast(rc)]) |kev| {
            const kind: Event.Kind = switch (kev.filter) {
                c.EVFILT.USER => {
                    woken.* = true;
                    continue;
                },
                c.EVFILT.READ => .readable,
                c.EVFILT.WRITE => .writable,
                c.EVFILT.PROC => .process_exit,
                else => continue,
            };
            out[count] = .{ .token = kev.udata, .kind = kind };
            count += 1;
        }
        return count;
    }
};

fn fd_change(fd: c.fd_t, filter: i16, flags: u16, token: Token) c.Kevent {
    return .{
        .ident = @intCast(fd),
        .filter = filter,
        .flags = flags,
        .fflags = 0,
        .data = 0,
        .udata = token,
    };
}

fn apply(kq: c.fd_t, changes: []const c.Kevent) error{SystemResources}!void {
    var out: [1]c.Kevent = undefined;
    const rc = c.kevent(kq, changes.ptr, @intCast(changes.len), &out, 0, null);
    if (rc < 0) return error.SystemResources;
}
