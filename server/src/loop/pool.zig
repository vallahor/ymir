//! A thread pool for blocking work (git, SQLite copies, checks). A job runs on a pool thread;
//! its token then goes to the pool's done queue and one loop signal wakes the owner, who
//! takes the finished tokens with `take_done`. The loop thread never blocks on a job.

const std = @import("std");
const assert = std.debug.assert;
const loop_module = @import("loop.zig");
const Loop = loop_module.Loop;
const Token = loop_module.Token;

pub const THREADS_MAX = 64;

pub const Job = struct {
    /// Runs on a pool thread. `context` belongs to the submitter until `token` comes back
    /// from `take_done`.
    run: *const fn (context: *anyopaque) void,
    context: *anyopaque,
    token: Token,
};

pub const Options = struct {
    threads: u32 = 4,
    /// Jobs queued, running or done but not taken; `submit` returns error.QueueFull past it.
    jobs_max: u32 = 256,
};

pub const Pool = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    loop: *Loop,
    signal_id: loop_module.SignalId,
    threads: []std.Thread,

    mutex: std.Io.Mutex = .init,
    condition: std.Io.Condition = .init,
    stopping: bool = false,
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
    /// `take_done`. The pool must not move after `start`.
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
        const threads = try gpa.alloc(std.Thread, options.threads);
        errdefer gpa.free(threads);
        const signal_id = try loop.signal_register(token);
        return .{
            .gpa = gpa,
            .io = io,
            .loop = loop,
            .signal_id = signal_id,
            .threads = threads,
            .jobs = jobs,
            .done = done,
        };
    }

    /// Starts the threads. On an error the threads already started are stopped.
    pub fn start(self: *Pool) std.Thread.SpawnError!void {
        for (self.threads, 0..) |*thread, index| {
            thread.* = std.Thread.spawn(.{ .stack_size = 1024 * 1024 }, worker, .{self}) catch |err| {
                self.stop_threads(self.threads[0..index]);
                return err;
            };
        }
    }

    /// Runs on the loop thread. Waits for the queued and running jobs to end.
    pub fn deinit(self: *Pool) void {
        self.stop_threads(self.threads);
        self.loop.signal_unregister(self.signal_id) catch unreachable;
        self.gpa.free(self.threads);
        self.gpa.free(self.jobs);
        self.gpa.free(self.done);
        self.* = undefined;
    }

    fn stop_threads(self: *Pool, threads: []std.Thread) void {
        self.mutex.lockUncancelable(self.io);
        self.stopping = true;
        self.condition.broadcast(self.io);
        self.mutex.unlock(self.io);
        for (threads) |thread| thread.join();
    }

    pub fn submit(self: *Pool, job: Job) error{ QueueFull, Stopping }!void {
        const capacity: u32 = @intCast(self.jobs.len);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.stopping) return error.Stopping;
        if (self.in_flight >= capacity) return error.QueueFull;
        self.jobs[(self.jobs_head + self.jobs_count) % capacity] = job;
        self.jobs_count += 1;
        self.in_flight += 1;
        self.condition.signal(self.io);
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

    fn worker(self: *Pool) void {
        const capacity: u32 = @intCast(self.jobs.len);
        while (true) {
            self.mutex.lockUncancelable(self.io);
            while (self.jobs_count == 0 and !self.stopping) {
                self.condition.waitUncancelable(self.io, &self.mutex);
            }
            if (self.jobs_count == 0) {
                self.mutex.unlock(self.io);
                return;
            }
            const job = self.jobs[self.jobs_head];
            self.jobs_head = (self.jobs_head + 1) % capacity;
            self.jobs_count -= 1;
            self.mutex.unlock(self.io);

            job.run(job.context);

            self.mutex.lockUncancelable(self.io);
            // `in_flight` counts this job until it is taken, so the ring has room.
            assert(self.done_count < capacity);
            self.done[(self.done_head + self.done_count) % capacity] = job.token;
            self.done_count += 1;
            self.mutex.unlock(self.io);
            self.loop.signal(self.signal_id);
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

test "loop pool: jobs run on pool threads and their tokens come back to the loop" {
    var system: SystemClock = .init(testing.io);
    var loop = try Loop.init(testing.allocator, testing.io, system.clock(), .{});
    defer loop.deinit();
    var pool = try Pool.init(testing.allocator, testing.io, &loop, 100, .{ .threads = 3, .jobs_max = 8 });
    try pool.start();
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
