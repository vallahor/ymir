//! A pool for blocking work (git, SQLite copies, checks). A job runs in a concurrent task of
//! one `Io.Group`; its token then goes to the pool's done queue and one loop signal wakes the
//! owner, who takes the finished tokens with `take_done`. The loop thread never runs or blocks
//! on a job: a task starts with `concurrent`, never inline.

const std = @import("std");
const assert = std.debug.assert;
const loop_module = @import("loop.zig");
const Loop = loop_module.Loop;
const Token = loop_module.Token;

pub const THREADS_MAX = 64;

pub const Job = struct {
    /// Runs in a pool task, on another thread. `context` belongs to the submitter until `token` comes back
    /// from `take_done`.
    run: *const fn (context: *anyopaque) void,
    context: *anyopaque,
    token: Token,
};

pub const Options = struct {
    /// Tasks that run jobs at once; more jobs wait in the queue.
    threads: u32 = 4,
    /// Jobs queued, running or done but not taken; `submit` returns error.QueueFull past it.
    jobs_max: u32 = 256,
};

pub const Pool = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    loop: *Loop,
    signal_id: loop_module.SignalId,
    /// The tasks; each runs jobs from the queue until it is empty.
    group: std.Io.Group = .init,
    tasks_max: u32,

    mutex: std.Io.Mutex = .init,
    stopping: bool = false,
    /// The tasks that run.
    running: u32 = 0,
    /// Ring of queued jobs.
    jobs: []Job,
    jobs_head: u32 = 0,
    jobs_count: u32 = 0,
    /// Ring of finished tokens.
    done: []Token,
    done_head: u32 = 0,
    done_count: u32 = 0,
    in_flight: u32 = 0,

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
        const jobs = try gpa.alloc(Job, options.jobs_max);
        errdefer gpa.free(jobs);
        const done = try gpa.alloc(Token, options.jobs_max);
        errdefer gpa.free(done);
        const signal_id = try loop.signal_register(token);
        return .{
            .gpa = gpa,
            .io = io,
            .loop = loop,
            .signal_id = signal_id,
            .tasks_max = options.threads,
            .jobs = jobs,
            .done = done,
        };
    }

    /// Runs on the loop thread. Waits for the queued and running jobs to end.
    pub fn deinit(self: *Pool) void {
        self.mutex.lockUncancelable(self.io);
        self.stopping = true;
        self.mutex.unlock(self.io);
        self.group.await(self.io) catch |err| switch (err) {
            error.Canceled => self.io.recancel(),
        };
        self.loop.signal_unregister(self.signal_id) catch unreachable;
        self.gpa.free(self.jobs);
        self.gpa.free(self.done);
        self.* = undefined;
    }

    /// Runs on the loop thread. A new task takes the job while fewer than `tasks_max` run;
    /// else the job waits in the queue for a running task.
    pub fn submit(self: *Pool, job: Job) error{ QueueFull, Stopping }!void {
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.stopping) return error.Stopping;
            if (self.in_flight >= self.jobs.len) return error.QueueFull;
            self.in_flight += 1;
            if (self.running >= self.tasks_max) return self.enqueue(job);
            self.running += 1;
        }
        // Outside the lock: the start can take a thread. `concurrent`, never `async`: the
        // loop thread must not run the job.
        self.group.concurrent(self.io, run_tasks, .{ self, job }) catch {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            self.running -= 1;
            // A running task takes the queue before it ends; with none, the job cannot run.
            if (self.running > 0) return self.enqueue(job);
            self.in_flight -= 1;
            return error.QueueFull;
        };
    }

    /// Under the mutex; `in_flight` already counts the job, so the ring has room.
    fn enqueue(self: *Pool, job: Job) void {
        const capacity: u32 = @intCast(self.jobs.len);
        assert(self.jobs_count < capacity);
        self.jobs[(self.jobs_head + self.jobs_count) % capacity] = job;
        self.jobs_count += 1;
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

    /// One task: runs `first`, then the queued jobs, and ends when the queue is empty. The
    /// jobs in flight bound the passes.
    fn run_tasks(self: *Pool, first: Job) void {
        const capacity: u32 = @intCast(self.jobs.len);
        var job = first;
        while (true) {
            job.run(job.context);

            self.mutex.lockUncancelable(self.io);
            // `in_flight` counts this job until it is taken, so the ring has room.
            assert(self.done_count < capacity);
            self.done[(self.done_head + self.done_count) % capacity] = job.token;
            self.done_count += 1;
            const more = self.jobs_count > 0;
            if (more) {
                job = self.jobs[self.jobs_head];
                self.jobs_head = (self.jobs_head + 1) % capacity;
                self.jobs_count -= 1;
            } else {
                self.running -= 1;
            }
            self.mutex.unlock(self.io);
            self.loop.signal(self.signal_id);
            if (!more) return;
        }
    }
};

const testing = std.testing;
const SystemClock = @import("../clock.zig").SystemClock;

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
    var pool = try Pool.init(testing.allocator, testing.io, &loop, 100, .{ .threads = 3, .jobs_max = 8 });
    defer pool.deinit();

    var squares: [8]Square = undefined;
    for (&squares, 0..) |*square, i| {
        square.* = .{ .input = i };
        try pool.submit(.{ .run = Square.run, .context = square, .token = i });
    }
    var dummy: Square = .{ .input = 0 };
    try testing.expectError(error.QueueFull, pool.submit(.{ .run = Square.run, .context = &dummy, .token = 99 }));

    var seen: u32 = 0;
    var events: [4]loop_module.Event = undefined;
    var tokens: [3]Token = undefined;
    var rounds: u32 = 0;
    while (seen != 0xff and rounds < 100) : (rounds += 1) {
        for (try loop.wait(&events, 5 * std.time.ns_per_s)) |ev| {
            try testing.expectEqual(loop_module.Event.Kind.signal, ev.kind);
            try testing.expectEqual(@as(Token, 100), ev.token);
            for (pool.take_done(&tokens)) |token| seen |= @as(u32, 1) << @intCast(token);
        }
    }
    try testing.expectEqual(@as(u32, 0xff), seen);
    for (squares, 0..) |square, i| try testing.expectEqual(@as(u64, i * i), square.output);
}
