//! One event loop per process: fd readiness (kqueue on macOS, epoll on Linux), overlapped
//! completions (I/O completion ports on Windows), process exit, coalesced timers, sticky
//! signals and a bounded cross-thread post queue with a wake.
//!
//! Why an own loop and not `std.Io`: the evented `std.Io` backends of Zig 0.17 are Kqueue,
//! Uring and Dispatch, built on fibers; Linux has no epoll backend and Windows has no
//! completion port backend, so two of the three targets would run on `Io.Threaded`, one
//! thread per blocking call. The server needs one thread that waits on sockets, pipes,
//! child exits and timers together, with no idle tick. `std.Io` stays in use for files,
//! clocks and locks.
//!
//! The loop does not call back into its owner. `wait` fills a caller buffer with events that
//! carry the token the owner chose for each source; the owner dispatches them. Every method
//! except `post` and `signal` must run on the thread that made the loop: a call from any
//! other thread returns error.WrongThread instead of touching kernel state.

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const Clock = @import("../clock.zig").Clock;
const event = @import("event.zig");
const timers_module = @import("timers.zig");

pub const Event = event.Event;
pub const Interest = event.Interest;
pub const Token = event.Token;
pub const TOKEN_MAX = event.TOKEN_MAX;
pub const TimerId = timers_module.TimerId;

pub const IS_WINDOWS = builtin.os.tag == .windows;

const Backend = switch (builtin.os.tag) {
    .linux => @import("epoll.zig").Backend,
    .windows => @import("iocp.zig").Backend,
    else => @import("kqueue.zig").Backend,
};
pub const ProcessWatch = switch (builtin.os.tag) {
    .linux => @import("epoll.zig").ProcessWatch,
    .windows => @import("iocp.zig").ProcessWatch,
    else => @import("kqueue.zig").ProcessWatch,
};
/// An fd on POSIX systems.
pub const Fd = std.c.fd_t;
/// A process id on POSIX systems, a process handle on Windows.
pub const ProcessRef = if (IS_WINDOWS) std.os.windows.HANDLE else std.c.pid_t;

pub const SIGNAL_MAX = 64;
pub const SignalId = u6;

pub const Error = error{ WrongThread, SystemResources };

/// One loop per thread; `post` and `signal` are the only calls from other threads.
threadlocal var thread_has_loop: bool = false;

const Posted = struct {
    token: Token,
    kind: Event.Kind,
};

pub const Options = struct {
    /// Capacity of the cross-thread post queue; `post` returns error.QueueFull past it.
    post_max: u32 = 1024,
    timers_max: u32 = 65_536,
    /// Timers due within this window after the first due timer fire in the same wake.
    coalesce_ns: u64 = std.time.ns_per_ms,
};

pub const Stats = struct {
    /// Kernel waits made; with no due work, each is one wakeup of the loop thread.
    kernel_waits: u64 = 0,
};

pub const Loop = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    clock: Clock,
    backend: Backend,
    timers: timers_module.Timers,
    owner: std.Thread.Id,
    coalesce_ns: u64,
    stats: Stats = .{},

    post_mutex: std.Io.Mutex = .init,
    post_ring: []Posted,
    post_head: u32 = 0,
    post_count: u32 = 0,

    signals_pending: std.atomic.Value(u64) = .init(0),
    signals_used: u64 = 0,
    signal_tokens: [SIGNAL_MAX]Token = @splat(0),

    /// The loop must not move while a pool or another thread holds a pointer to it.
    pub fn init(
        gpa: std.mem.Allocator,
        io: std.Io,
        clock: Clock,
        options: Options,
    ) error{ LoopExists, SystemResources, OutOfMemory }!Loop {
        assert(options.post_max > 0);
        if (thread_has_loop) return error.LoopExists;
        const post_ring = try gpa.alloc(Posted, options.post_max);
        errdefer gpa.free(post_ring);
        var backend = try Backend.init(gpa);
        errdefer backend.deinit();
        thread_has_loop = true;
        return .{
            .gpa = gpa,
            .io = io,
            .clock = clock,
            .backend = backend,
            .timers = .init(options.timers_max),
            .owner = std.Thread.getCurrentId(),
            .coalesce_ns = options.coalesce_ns,
            .post_ring = post_ring,
        };
    }

    /// Must run on the owner thread.
    pub fn deinit(self: *Loop) void {
        assert(self.owner == std.Thread.getCurrentId());
        self.backend.deinit();
        self.timers.deinit(self.gpa);
        self.gpa.free(self.post_ring);
        thread_has_loop = false;
        self.* = undefined;
    }

    fn check_thread(self: *const Loop) error{WrongThread}!void {
        if (self.owner != std.Thread.getCurrentId()) return error.WrongThread;
    }

    pub fn now_ns(self: *const Loop) u64 {
        return self.clock.monotonic_ns();
    }

    // Timers.

    pub fn timer_at(
        self: *Loop,
        deadline_ns: u64,
        token: Token,
    ) error{ WrongThread, OutOfMemory, TooManyTimers }!TimerId {
        try self.check_thread();
        assert(token <= TOKEN_MAX);
        return self.timers.add(self.gpa, deadline_ns, token);
    }

    pub fn timer_after(
        self: *Loop,
        delay_ns: u64,
        token: Token,
    ) error{ WrongThread, OutOfMemory, TooManyTimers }!TimerId {
        return self.timer_at(self.now_ns() +| delay_ns, token);
    }

    /// Returns false when the timer already fired or was cancelled.
    pub fn timer_cancel(self: *Loop, id: TimerId) error{WrongThread}!bool {
        try self.check_thread();
        return self.timers.cancel(id);
    }

    // Kernel sources.

    pub fn watch_fd(self: *Loop, fd: Fd, interest: Interest, token: Token) Error!void {
        if (IS_WINDOWS) @compileError("Windows has no fd readiness: use associate");
        try self.check_thread();
        assert(token <= TOKEN_MAX);
        return self.backend.watch_fd(fd, interest, token);
    }

    pub fn unwatch_fd(self: *Loop, fd: Fd) error{WrongThread}!void {
        if (IS_WINDOWS) @compileError("Windows has no fd readiness");
        try self.check_thread();
        self.backend.unwatch_fd(fd);
    }

    /// Windows: completions of overlapped operations on `handle` arrive with `token`.
    pub fn associate(self: *Loop, handle: std.os.windows.HANDLE, token: Token) Error!void {
        if (!IS_WINDOWS) @compileError("associate is the Windows completion model");
        try self.check_thread();
        assert(token <= TOKEN_MAX);
        return self.backend.associate(handle, token);
    }

    /// One `process_exit` event arrives with `token` when the process ends. The process must
    /// not be reaped before that event. Call `unwatch_process` after the event or to stop.
    pub fn watch_process(
        self: *Loop,
        process: ProcessRef,
        token: Token,
    ) error{ WrongThread, SystemResources, TooManyProcessWatches, QueueFull }!?ProcessWatch {
        try self.check_thread();
        assert(token <= TOKEN_MAX);
        const watch = self.backend.watch_process(process, token) catch |err| switch (err) {
            error.ProcessGone => {
                // The process ended before the watch: report the exit through the queue.
                try self.push_posted(.{ .token = token, .kind = .process_exit });
                return null;
            },
            else => |e| return e,
        };
        return watch;
    }

    pub fn unwatch_process(self: *Loop, watch: ProcessWatch) error{WrongThread}!void {
        try self.check_thread();
        self.backend.unwatch_process(watch);
    }

    // Cross-thread calls.

    /// Thread-safe. Queues one `posted` event and wakes the loop.
    pub fn post(self: *Loop, token: Token) error{QueueFull}!void {
        assert(token <= TOKEN_MAX);
        return self.push_posted(.{ .token = token, .kind = .posted });
    }

    fn push_posted(self: *Loop, item: Posted) error{QueueFull}!void {
        const capacity: u32 = @intCast(self.post_ring.len);
        self.post_mutex.lockUncancelable(self.io);
        if (self.post_count >= capacity) {
            self.post_mutex.unlock(self.io);
            return error.QueueFull;
        }
        self.post_ring[(self.post_head + self.post_count) % capacity] = item;
        self.post_count += 1;
        const was_empty = self.post_count == 1;
        self.post_mutex.unlock(self.io);
        // The wake is sticky: one wake per empty-to-nonempty change is enough.
        if (was_empty) self.backend.wake();
    }

    /// Registers a sticky signal: any number of `signal` calls before the next wait give one
    /// `signal` event with `token`. A signal never fails and needs no queue space.
    pub fn signal_register(self: *Loop, token: Token) error{ WrongThread, TooManySignals }!SignalId {
        try self.check_thread();
        assert(token <= TOKEN_MAX);
        if (self.signals_used == std.math.maxInt(u64)) return error.TooManySignals;
        const id: SignalId = @intCast(@ctz(~self.signals_used));
        self.signals_used |= @as(u64, 1) << id;
        self.signal_tokens[id] = token;
        return id;
    }

    pub fn signal_unregister(self: *Loop, id: SignalId) error{WrongThread}!void {
        try self.check_thread();
        const bit = @as(u64, 1) << id;
        assert(self.signals_used & bit != 0);
        self.signals_used &= ~bit;
        _ = self.signals_pending.fetchAnd(~bit, .acq_rel);
    }

    /// Thread-safe.
    pub fn signal(self: *Loop, id: SignalId) void {
        const bit = @as(u64, 1) << id;
        const before = self.signals_pending.fetchOr(bit, .acq_rel);
        if (before & bit == 0) self.backend.wake();
    }

    // Waiting.

    /// Waits until at least one event is ready, the next timer is due or `timeout_ns` passes
    /// (null: no limit), then fills `out`. Events that do not fit stay for the next call.
    pub fn wait(self: *Loop, out: []Event, timeout_ns: ?u64) Error![]Event {
        try self.check_thread();
        assert(out.len > 0);
        var count = self.collect_ready(out, 0);
        if (count < out.len) {
            var timeout = timeout_ns;
            if (count > 0) {
                timeout = 0;
            } else if (self.timers.next_deadline()) |deadline| {
                const until = deadline -| self.now_ns();
                timeout = if (timeout) |limit| @min(limit, until) else until;
            }
            var woken = false;
            self.stats.kernel_waits += 1;
            count += try self.backend.poll(out[count..], timeout, &woken);
            count = self.collect_ready(out, count);
        }
        return out[0..count];
    }

    fn collect_ready(self: *Loop, out: []Event, start: usize) usize {
        var count = start;
        const limit_ns = self.now_ns() +| self.coalesce_ns;
        while (count < out.len) : (count += 1) {
            const due = self.timers.pop_due(limit_ns) orelse break;
            out[count] = .{ .token = due.token, .kind = .timer };
        }
        if (count < out.len) {
            const pending = self.signals_pending.swap(0, .acq_rel) & self.signals_used;
            var rest = pending;
            while (rest != 0 and count < out.len) : (count += 1) {
                const id: SignalId = @intCast(@ctz(rest));
                rest &= rest - 1;
                out[count] = .{ .token = self.signal_tokens[id], .kind = .signal };
            }
            // Signals that did not fit stay set for the next wait.
            if (rest != 0) _ = self.signals_pending.fetchOr(rest, .acq_rel);
        }
        if (count < out.len) {
            const capacity: u32 = @intCast(self.post_ring.len);
            self.post_mutex.lockUncancelable(self.io);
            while (self.post_count > 0 and count < out.len) : (count += 1) {
                const item = self.post_ring[self.post_head];
                self.post_head = (self.post_head + 1) % capacity;
                self.post_count -= 1;
                out[count] = .{ .token = item.token, .kind = item.kind };
            }
            self.post_mutex.unlock(self.io);
        }
        return count;
    }
};

const testing = std.testing;
const FakeClock = @import("../clock.zig").FakeClock;
const SystemClock = @import("../clock.zig").SystemClock;

test "loop: due timers within the window fire in one wait; a cancelled one never fires" {
    var fake: FakeClock = .{};
    var loop = try Loop.init(testing.allocator, testing.io, fake.clock(), .{});
    defer loop.deinit();
    _ = try loop.timer_after(10 * std.time.ns_per_ms, 1);
    _ = try loop.timer_after(10 * std.time.ns_per_ms + 500 * std.time.ns_per_us, 2);
    const late = try loop.timer_after(30 * std.time.ns_per_ms, 3);
    var buffer: [8]Event = undefined;
    try testing.expectEqual(@as(usize, 0), (try loop.wait(&buffer, 0)).len);
    fake.advance_ns(10 * std.time.ns_per_ms);
    const events = try loop.wait(&buffer, 0);
    try testing.expectEqual(@as(usize, 2), events.len);
    try testing.expectEqual(@as(Token, 1), events[0].token);
    try testing.expectEqual(Event.Kind.timer, events[0].kind);
    try testing.expectEqual(@as(Token, 2), events[1].token);
    try testing.expect(try loop.timer_cancel(late));
    try testing.expect(!try loop.timer_cancel(late));
    fake.advance_ns(60 * std.time.ns_per_ms);
    try testing.expectEqual(@as(usize, 0), (try loop.wait(&buffer, 0)).len);
}

test "loop: a real timer wakes a blocking wait once, with no polling" {
    var system: SystemClock = .init(testing.io);
    var loop = try Loop.init(testing.allocator, testing.io, system.clock(), .{});
    defer loop.deinit();
    const start = loop.now_ns();
    _ = try loop.timer_after(20 * std.time.ns_per_ms, 7);
    var buffer: [4]Event = undefined;
    var events: []Event = &.{};
    var rounds: u32 = 0;
    while (events.len == 0 and rounds < 10) : (rounds += 1) events = try loop.wait(&buffer, null);
    try testing.expectEqual(@as(usize, 1), events.len);
    try testing.expectEqual(@as(Token, 7), events[0].token);
    try testing.expect(loop.now_ns() - start >= 19 * std.time.ns_per_ms);
    // One wait, or two when the kernel returned up to the coalesce window early.
    try testing.expect(loop.stats.kernel_waits <= 2);
}

fn post_later(loop: *Loop, token: Token) void {
    testing.io.sleep(.fromMilliseconds(10), .awake) catch |err| switch (err) {
        error.Canceled => {},
    };
    loop.post(token) catch unreachable;
}

test "loop: a post from another thread wakes a blocking wait" {
    var system: SystemClock = .init(testing.io);
    var loop = try Loop.init(testing.allocator, testing.io, system.clock(), .{});
    defer loop.deinit();
    const thread = try std.Thread.spawn(.{}, post_later, .{ &loop, 42 });
    var buffer: [4]Event = undefined;
    var events: []Event = &.{};
    var rounds: u32 = 0;
    while (events.len == 0 and rounds < 10) : (rounds += 1) {
        events = try loop.wait(&buffer, 5 * std.time.ns_per_s);
    }
    thread.join();
    try testing.expectEqual(@as(usize, 1), events.len);
    try testing.expectEqual(Event.Kind.posted, events[0].kind);
    try testing.expectEqual(@as(Token, 42), events[0].token);
}

test "loop: the post queue stops at its limit" {
    var fake: FakeClock = .{};
    var loop = try Loop.init(testing.allocator, testing.io, fake.clock(), .{ .post_max = 2 });
    defer loop.deinit();
    try loop.post(1);
    try loop.post(2);
    try testing.expectError(error.QueueFull, loop.post(3));
    var buffer: [1]Event = undefined;
    try testing.expectEqual(@as(Token, 1), (try loop.wait(&buffer, 0))[0].token);
    try testing.expectEqual(@as(Token, 2), (try loop.wait(&buffer, 0))[0].token);
    try loop.post(3);
}

test "loop: many signals before a wait give one event" {
    var fake: FakeClock = .{};
    var loop = try Loop.init(testing.allocator, testing.io, fake.clock(), .{});
    defer loop.deinit();
    const id = try loop.signal_register(9);
    loop.signal(id);
    loop.signal(id);
    var buffer: [4]Event = undefined;
    const events = try loop.wait(&buffer, 0);
    try testing.expectEqual(@as(usize, 1), events.len);
    try testing.expectEqual(Event.Kind.signal, events[0].kind);
    try testing.expectEqual(@as(Token, 9), events[0].token);
    try testing.expectEqual(@as(usize, 0), (try loop.wait(&buffer, 0)).len);
    try loop.signal_unregister(id);
}

const WrongThreadResult = struct {
    const TimerResult = error{ Unset, WrongThread, OutOfMemory, TooManyTimers };
    const InitResult = error{ Unset, LoopExists, SystemResources, OutOfMemory };

    timer: TimerResult!TimerId = error.Unset,
    second_loop: InitResult!void = error.Unset,
};

fn call_from_other_thread(loop: *Loop, result: *WrongThreadResult) void {
    result.timer = loop.timer_after(1, 1);
}

fn second_loop_on_thread(clock: Clock, result: *WrongThreadResult) void {
    var first = Loop.init(testing.allocator, testing.io, clock, .{}) catch |err| {
        result.second_loop = err;
        return;
    };
    defer first.deinit();
    if (Loop.init(testing.allocator, testing.io, clock, .{})) |second| {
        var copy = second;
        copy.deinit();
        result.second_loop = {};
    } else |err| {
        result.second_loop = err;
    }
}

test "loop: calls from a thread without the loop are refused" {
    var fake: FakeClock = .{};
    var loop = try Loop.init(testing.allocator, testing.io, fake.clock(), .{});
    defer loop.deinit();
    var result: WrongThreadResult = .{};
    const thread = try std.Thread.spawn(.{}, call_from_other_thread, .{ &loop, &result });
    thread.join();
    try testing.expectError(error.WrongThread, result.timer);
    try testing.expectError(error.LoopExists, Loop.init(testing.allocator, testing.io, fake.clock(), .{}));
    const other = try std.Thread.spawn(.{}, second_loop_on_thread, .{ fake.clock(), &result });
    other.join();
    try testing.expectError(error.LoopExists, result.second_loop);
}

test "loop: a pipe with data is readable" {
    if (IS_WINDOWS) return error.SkipZigTest;
    var fake: FakeClock = .{};
    var loop = try Loop.init(testing.allocator, testing.io, fake.clock(), .{});
    defer loop.deinit();
    var fds: [2]std.c.fd_t = undefined;
    try testing.expectEqual(@as(c_int, 0), std.c.pipe(&fds));
    defer _ = std.c.close(fds[0]);
    defer _ = std.c.close(fds[1]);
    try loop.watch_fd(fds[0], .{ .read = true }, 5);
    var buffer: [4]Event = undefined;
    try testing.expectEqual(@as(usize, 0), (try loop.wait(&buffer, 0)).len);
    try testing.expectEqual(@as(isize, 1), std.c.write(fds[1], "x", 1));
    const events = try loop.wait(&buffer, std.time.ns_per_s);
    try testing.expectEqual(@as(usize, 1), events.len);
    try testing.expectEqual(Event.Kind.readable, events[0].kind);
    try testing.expectEqual(@as(Token, 5), events[0].token);
    try loop.unwatch_fd(fds[0]);
    try testing.expectEqual(@as(usize, 0), (try loop.wait(&buffer, 0)).len);
}
