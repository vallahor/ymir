//! A pool for blocking work (git, SQLite copies, checks). A job runs in a concurrent task of
//! one `Io.Group`; its token then goes to the pool's done queue and one loop signal wakes the
//! owner, who takes the finished tokens with `take_done`. The loop thread never runs or blocks
//! on a job: a task starts with `concurrent`, never inline.

const Pool = @This();

const std = @import("std");
const assert = std.debug.assert;
const Loop = @import("loop.zig");
const Token = Loop.Token;

gpa: std.mem.Allocator,
io: std.Io,
loop: *Loop,
signal_id: Loop.SignalId,
/// The tasks; each runs jobs from the queue until it is empty.
group: std.Io.Group = .init,
tasks_max: u32,
/// The task that cancels and joins `group` for `stop_timeout`; null: none runs.
joiner: ?std.Io.Future(void) = null,
/// Set by the joiner when every task of `group` ended.
joined: std.Io.Event = .unset,

mutex: std.Io.Mutex = .init,
stopping: bool = false,
/// The tasks that run, and how many of them run a job of each class.
running: u32 = 0,
class_running: [CLASS_COUNT]u32 = @splat(0),
/// Queued jobs of all classes, and one ring for each class.
jobs_count: u32 = 0,
queues: [CLASS_COUNT]Queue,
/// Ring of finished tokens.
done: []Token,
done_head: u32 = 0,
done_count: u32 = 0,
in_flight: u32 = 0,

pub const THREADS_MAX = 64;

/// What can wait for what. A slow job must not hold the threads that a request needs.
pub const Class = enum {
    /// Starts a session runner: each request of that session waits for it. The host submits
    /// one at a time, and one task more than `threads` serves it, so it does not wait here.
    launch,
    /// A client waits for the reply.
    request,
    /// A Git read with a time limit of some seconds, whose reply a client waits for. At most half
    /// of the threads. It does not wait for a background job. With 3 threads or more, one thread
    /// stays for requests; with 2, a read and a background job can take both.
    git_read,
    /// Git, a copy or the delete of a tree: can take minutes. At most half of the threads.
    background,
};
const CLASS_COUNT = @typeInfo(Class).@"enum".field_names.len;

const Queue = struct {
    jobs: []Job,
    head: u32 = 0,
    count: u32 = 0,

    fn push(queue: *Queue, job: Job) void {
        const capacity: u32 = @intCast(queue.jobs.len);
        assert(queue.count < capacity);
        queue.jobs[(queue.head + queue.count) % capacity] = job;
        queue.count += 1;
    }

    fn pop(queue: *Queue) ?Job {
        if (queue.count == 0) return null;
        const job = queue.jobs[queue.head];
        queue.head = (queue.head + 1) % @as(u32, @intCast(queue.jobs.len));
        queue.count -= 1;
        return job;
    }
};

pub const Job = struct {
    /// Runs in a pool task, on another thread. `context` belongs to the submitter until `token`
    /// comes back
    /// from `take_done`.
    run: *const fn (context: *anyopaque) void,
    context: *anyopaque,
    token: Token,
    class: Class = .request,
};

pub const Options = struct {
    /// Tasks that run jobs at once; more jobs wait in the queue.
    threads: u32 = 4,
    /// Jobs queued, running or done but not taken; `submit` returns error.QueueFull past it.
    jobs_max: u32 = 256,
};

/// Runs on the loop thread. A `signal` event with `token` means finished jobs wait in
/// `take_done`. The pool must not move after the first `submit`.
pub fn init(
    gpa: std.mem.Allocator,
    io: std.Io,
    loop: *Loop,
    token: Token,
    options: Options,
) error{ OutOfMemory, WrongThread, TooManySignals }!Pool {
    assert(options.threads > 0 and options.threads <= THREADS_MAX);
    assert(options.jobs_max > 0);
    const jobs = try gpa.alloc(Job, @as(usize, options.jobs_max) * CLASS_COUNT);
    errdefer gpa.free(jobs);
    const done = try gpa.alloc(Token, options.jobs_max);
    errdefer gpa.free(done);
    const signal_id = try loop.signal_register(token);
    var queues: [CLASS_COUNT]Queue = undefined;
    for (&queues, 0..) |*queue, index| {
        queue.* = .{ .jobs = jobs[index * options.jobs_max ..][0..options.jobs_max] };
    }
    return .{
        .gpa = gpa,
        .io = io,
        .loop = loop,
        .signal_id = signal_id,
        .tasks_max = options.threads,
        .queues = queues,
        .done = done,
    };
}

pub const StopError = error{ Timeout, Canceled, ConcurrencyUnavailable };

/// Runs on the loop thread. Closes admission, cancels the running jobs and waits for all
/// tasks until `timeout`. Finished tokens remain available to the owner. On error a task
/// can still run: the pool and every job context stay in use. The owner can call it again
/// or end the process; it never frees them.
pub fn stop_timeout(self: *Pool, timeout: std.Io.Timeout) StopError!void {
    self.mutex.lockUncancelable(self.io);
    self.stopping = true;
    self.mutex.unlock(self.io);
    if (self.joiner == null) {
        if (self.group.token.load(.acquire) == null) return;
        self.joined = .unset;
        self.joiner = try self.io.concurrent(cancel_and_join, .{self});
    }
    try self.joined.waitTimeout(self.io, timeout);
    self.joiner.?.await(self.io);
    self.joiner = null;
}

fn cancel_and_join(self: *Pool) void {
    self.group.cancel(self.io);
    self.joined.set(self.io);
}

/// Closes admission and joins all tasks with no time limit. Finished tokens remain
/// available to the owner.
pub fn stop(self: *Pool) void {
    self.mutex.lockUncancelable(self.io);
    self.stopping = true;
    self.mutex.unlock(self.io);
    // A `stop_timeout` that timed out left its joiner: it ends when the tasks end.
    if (self.joiner) |*joiner| {
        joiner.await(self.io);
        self.joiner = null;
        return;
    }
    self.group.await(self.io) catch |err| switch (err) {
        error.Canceled => self.io.recancel(),
    };
}

pub fn deinit(self: *Pool) void {
    self.stop();
    self.loop.signal_unregister(self.signal_id) catch unreachable;
    self.gpa.free(self.queues[0].jobs.ptr[0 .. self.done.len * CLASS_COUNT]);
    self.gpa.free(self.done);
    self.* = undefined;
}

/// Runs on the loop thread. A new task takes the job while its class has room (`has_room`);
/// else the job waits in the queue of its class for a running task.
pub fn submit(self: *Pool, job: Job) error{ QueueFull, Stopping }!void {
    {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.stopping) return error.Stopping;
        if (self.in_flight >= self.done.len) return error.QueueFull;
        self.in_flight += 1;
        if (!self.has_room(job.class)) return self.enqueue(job);
        self.count_start(job.class);
    }
    // Outside the lock: the start can take a thread. `concurrent`, never `async`: the
    // loop thread must not run the job.
    self.group.concurrent(self.io, run_tasks, .{ self, job }) catch {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.count_end(job.class);
        // A running task takes the queue before it ends; with none, the job cannot run.
        if (self.running > 0) return self.enqueue(job);
        self.in_flight -= 1;
        return error.QueueFull;
    };
}

/// Under the mutex; `in_flight` already counts the job, so the ring has room.
fn enqueue(self: *Pool, job: Job) void {
    self.queues[@backingInt(job.class)].push(job);
    self.jobs_count += 1;
}

/// Under the mutex: true when one more job of `class` can start now.
fn has_room(self: *const Pool, class: Class) bool {
    return switch (class) {
        .launch => self.running < self.tasks_max + 1,
        .request => self.running < self.tasks_max,
        .git_read, .background => self.running < self.tasks_max and
            self.running_of(class) < @max(1, self.tasks_max / 2) and
            self.running_of(.git_read) + self.running_of(.background) <
                @max(2, self.tasks_max - 1),
    };
}

fn running_of(self: *const Pool, class: Class) u32 {
    return self.class_running[@backingInt(class)];
}

fn count_start(self: *Pool, class: Class) void {
    self.running += 1;
    self.class_running[@backingInt(class)] += 1;
}

fn count_end(self: *Pool, class: Class) void {
    self.running -= 1;
    self.class_running[@backingInt(class)] -= 1;
}

/// Under the mutex: the next queued job whose class has room, in the order of `Class`.
fn next_job(self: *Pool) ?Job {
    for (std.enums.values(Class)) |class| {
        if (!self.has_room(class)) continue;
        const job = self.queues[@backingInt(class)].pop() orelse continue;
        self.jobs_count -= 1;
        return job;
    }
    return null;
}

/// Moves finished tokens into `out` and returns them; call it after the pool's signal.
pub fn take_done(self: *Pool, out: []Token) []Token {
    const capacity: u32 = @intCast(self.done.len);
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    var count: usize = 0;
    while (self.done_count > 0 and count < out.len) : (count += 1) {
        out[count] = self.done[self.done_head];
        self.done_head = (self.done_head + 1) % capacity;
        self.done_count -= 1;
        self.in_flight -= 1;
    }
    // Tokens that did not fit need another signal so the owner comes back for them.
    if (self.done_count > 0) self.loop.signal(self.signal_id);
    return out[0..count];
}

/// One task: runs `first`, then the queued jobs that have room, and ends when there is none.
/// A job that stays queued has a running task of a class that keeps it out, which takes it when
/// it ends. The jobs in flight bound the passes.
fn run_tasks(self: *Pool, first: Job) void {
    const capacity: u32 = @intCast(self.done.len);
    var job = first;
    // New submissions can extend this drain until the queue is next empty.
    while (true) {
        job.run(job.context);

        self.mutex.lockUncancelable(self.io);
        // `in_flight` counts this job until it is taken, so the ring has room.
        assert(self.done_count < capacity);
        self.done[(self.done_head + self.done_count) % capacity] = job.token;
        self.done_count += 1;
        self.count_end(job.class);
        const next = self.next_job();
        if (next) |queued| self.count_start(queued.class);
        self.mutex.unlock(self.io);
        self.loop.signal(self.signal_id);
        job = next orelse return;
    }
}

const testing = std.testing;
const SystemClock = @import("../clock.zig").SystemClock;

const Gate = struct {
    started: std.Io.Event = .unset,
    release: std.Io.Event = .unset,
    cancelled: bool = false,

    /// Waits for `release` at a cancelation point.
    fn wait(context: *anyopaque) void {
        const self: *Gate = @ptrCast(@alignCast(context));
        self.started.set(testing.io);
        self.release.waitTimeout(testing.io, seconds(5)) catch |err| {
            self.cancelled = err == error.Canceled;
        };
    }

    /// Waits for `release` and ignores cancelation, as a blocking C call does.
    fn hold(context: *anyopaque) void {
        const self: *Gate = @ptrCast(@alignCast(context));
        self.started.set(testing.io);
        self.release.waitUncancelable(testing.io);
    }
};

fn seconds(count: i64) std.Io.Timeout {
    return .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(count) } };
}

test "loop pool: stop cancels an executing job before it returns the token" {
    var system: SystemClock = .init(testing.io);
    var loop = try Loop.init(testing.allocator, testing.io, system.clock(), .{});
    defer loop.deinit();
    var pool = try Pool.init(testing.allocator, testing.io, &loop, 100, .{});
    defer pool.deinit();
    var gate: Gate = .{};
    try pool.submit(.{ .run = Gate.wait, .context = &gate, .token = 7 });
    try gate.started.waitTimeout(testing.io, seconds(2));
    try pool.stop_timeout(seconds(2));
    try testing.expect(gate.cancelled);
    var tokens: [1]Token = undefined;
    try testing.expectEqualSlices(Token, &.{7}, pool.take_done(&tokens));
    try testing.expectError(error.Stopping, pool.submit(.{
        .run = Gate.wait,
        .context = &gate,
        .token = 8,
    }));
}

test "loop pool: a stop timeout keeps the context of a job that still runs" {
    var system: SystemClock = .init(testing.io);
    var loop = try Loop.init(testing.allocator, testing.io, system.clock(), .{});
    defer loop.deinit();
    var pool = try Pool.init(testing.allocator, testing.io, &loop, 100, .{});
    defer pool.deinit();
    var gate: Gate = .{};
    // Before `pool.deinit`: a failed check does not leave the task blocked.
    defer gate.release.set(testing.io);
    try pool.submit(.{ .run = Gate.hold, .context = &gate, .token = 9 });
    try gate.started.waitTimeout(testing.io, seconds(2));
    const short: std.Io.Timeout = .{ .duration = .{
        .clock = .awake,
        .raw = .fromMilliseconds(20),
    } };
    try testing.expectError(error.Timeout, pool.stop_timeout(short));
    // The job still owns its context and its token.
    var tokens: [1]Token = undefined;
    try testing.expectEqual(0, pool.take_done(&tokens).len);
    try testing.expectEqual(1, pool.in_flight);
    gate.release.set(testing.io);
    try pool.stop_timeout(seconds(2));
    try testing.expectEqualSlices(Token, &.{9}, pool.take_done(&tokens));
}

test "loop pool: a Git read does not wait for the background jobs" {
    var system: SystemClock = .init(testing.io);
    var loop = try Loop.init(testing.allocator, testing.io, system.clock(), .{});
    defer loop.deinit();
    var pool = try Pool.init(testing.allocator, testing.io, &loop, 100, .{});
    defer pool.deinit();
    var slow: [4]Gate = @splat(.{});
    defer for (&slow) |*gate| gate.release.set(testing.io);
    for (&slow, 0..) |*gate, i| try pool.submit(.{
        .run = Gate.wait,
        .context = gate,
        .token = i,
        .class = .background,
    });
    var reads: [2]Gate = @splat(.{});
    defer for (&reads) |*gate| gate.release.set(testing.io);
    for (&reads, 10..) |*gate, i| try pool.submit(.{
        .run = Gate.wait,
        .context = gate,
        .token = i,
        .class = .git_read,
    });
    try reads[0].started.waitTimeout(testing.io, seconds(2));
    // The last thread is for a request, not for the second read.
    var request: Gate = .{};
    defer request.release.set(testing.io);
    try pool.submit(.{ .run = Gate.wait, .context = &request, .token = 20 });
    try request.started.waitTimeout(testing.io, seconds(2));
    try testing.expect(!reads[1].started.isSet());
    // The queued read comes before the queued background jobs.
    slow[0].release.set(testing.io);
    try reads[1].started.waitTimeout(testing.io, seconds(2));
    try testing.expect(!slow[2].started.isSet());
}

test "loop pool: slow background jobs leave a thread for a request and a launch" {
    var system: SystemClock = .init(testing.io);
    var loop = try Loop.init(testing.allocator, testing.io, system.clock(), .{});
    defer loop.deinit();
    var pool = try Pool.init(testing.allocator, testing.io, &loop, 100, .{});
    defer pool.deinit();
    var slow: [4]Gate = @splat(.{});
    for (&slow, 0..) |*gate, i| {
        const token: Token = i;
        try pool.submit(.{
            .run = Gate.wait,
            .context = gate,
            .token = token,
            .class = .background,
        });
    }
    defer for (&slow) |*gate| gate.release.set(testing.io);
    var requests: [2]Gate = @splat(.{});
    defer for (&requests) |*gate| gate.release.set(testing.io);
    for (&requests) |*gate| {
        try pool.submit(.{ .run = Gate.wait, .context = gate, .token = 10 });
        try gate.started.waitTimeout(testing.io, seconds(2));
    }
    var launch: Gate = .{};
    defer launch.release.set(testing.io);
    try pool.submit(.{ .run = Gate.wait, .context = &launch, .token = 20, .class = .launch });
    try launch.started.waitTimeout(testing.io, seconds(2));
    try testing.expect(!slow[2].started.isSet());
    // A queued background job starts when one of its class ends.
    slow[0].release.set(testing.io);
    launch.release.set(testing.io);
    try slow[2].started.waitTimeout(testing.io, seconds(2));
}

const Square = struct {
    input: u64,
    output: u64 = 0,

    fn run(context: *anyopaque) void {
        const self: *Square = @ptrCast(@alignCast(context));
        self.output = self.input * self.input;
    }
};

test "loop pool: jobs run in pool tasks and their tokens come back to the loop" {
    var system: SystemClock = .init(testing.io);
    var loop = try Loop.init(testing.allocator, testing.io, system.clock(), .{});
    defer loop.deinit();
    var pool = try Pool.init(
        testing.allocator,
        testing.io,
        &loop,
        100,
        .{ .threads = 3, .jobs_max = 8 },
    );
    defer pool.deinit();

    var squares: [8]Square = undefined;
    for (&squares, 0..) |*square, i| {
        square.* = .{ .input = i };
        try pool.submit(.{ .run = Square.run, .context = square, .token = i });
    }
    var dummy: Square = .{ .input = 0 };
    try testing.expectError(
        error.QueueFull,
        pool.submit(.{ .run = Square.run, .context = &dummy, .token = 99 }),
    );

    var seen: u32 = 0;
    var events: [4]Loop.Event = undefined;
    var tokens: [3]Token = undefined;
    var rounds: u32 = 0;
    while (seen != 0xff and rounds < 100) : (rounds += 1) {
        for (try loop.wait(&events, 5 * std.time.ns_per_s)) |ev| {
            try testing.expectEqual(Loop.Event.Kind.signal, ev.kind);
            try testing.expectEqual(@as(Token, 100), ev.token);
            for (pool.take_done(&tokens)) |token| seen |= @as(u32, 1) << @intCast(token);
        }
    }
    try testing.expectEqual(@as(u32, 0xff), seen);
    for (squares, 0..) |square, i| try testing.expectEqual(@as(u64, i * i), square.output);
}
