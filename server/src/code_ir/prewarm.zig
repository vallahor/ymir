//! Background pre-warm of the CodeIr caches (docs/architecture/code-ir-design.md §9.2): a
//! bounded pool of worker threads takes the files of a workspace and lowers each missing or
//! stale file into the disk cache and the memory cache, off the main thread, so that the
//! buffers are warm and mapped when the queries come. The host gives the lowering through
//! `Warmer`, so built-in and installed grammars warm the same way. `stop` cancels: a worker
//! ends after its current file.
const Prewarm = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;

pub const WORKERS_MAX: u32 = 8;
pub const FILES_MAX: u32 = 1 << 20;

pub const Outcome = enum { cached, lowered, skipped, failed };

/// The lowering of one file. `canceled` is set when the pre-warm is canceled; a long lowering
/// checks it between steps.
pub const Warmer = struct {
    context: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        warm: *const fn (
            context: *anyopaque,
            worker: u32,
            path: []const u8,
            canceled: *const std.atomic.Value(bool),
        ) Outcome,
    };

    /// `worker` is the slot of the calling worker (below `WORKERS_MAX`): state kept per slot
    /// (a parser) needs no lock.
    pub fn warm(
        warmer: Warmer,
        worker: u32,
        path: []const u8,
        canceled: *const std.atomic.Value(bool),
    ) Outcome {
        assert(worker < WORKERS_MAX);
        return warmer.vtable.warm(warmer.context, worker, path, canceled);
    }
};

pub const Options = struct {
    workers: u32 = 2,
    /// Files past this count are not warmed.
    files_max: u32 = 100_000,
};

pub const StartError = Allocator.Error || error{ThreadFailed};

pub const Stats = struct {
    total: u32,
    done: u32,
    cached: u32,
    lowered: u32,
    skipped: u32,
    failed: u32,
    canceled: bool,
};

gpa: Allocator,
warmer: Warmer,
/// The file paths, copied into one arena.
arena: std.heap.ArenaAllocator,
paths: []const []const u8,
next: std.atomic.Value(u32) = .init(0),
done: std.atomic.Value(u32) = .init(0),
outcomes: std.enums.EnumArray(Outcome, std.atomic.Value(u32)) = .initFill(.init(0)),
stop_flag: std.atomic.Value(bool) = .init(false),
threads: [WORKERS_MAX]std.Thread = undefined,
thread_count: u32 = 0,
joined: bool = false,

/// Starts the workers on a copy of `paths`. The caller ends the pre-warm with `stop` (cancel)
/// or `wait` then `stop`.
pub fn start(
    gpa: Allocator,
    warmer: Warmer,
    paths: []const []const u8,
    options: Options,
) StartError!*Prewarm {
    assert(options.workers > 0);
    const kept = paths[0..@min(paths.len, options.files_max, FILES_MAX)];
    const prewarm = try gpa.create(Prewarm);
    errdefer gpa.destroy(prewarm);
    prewarm.* = .{ .gpa = gpa, .warmer = warmer, .arena = .init(gpa), .paths = &.{} };
    errdefer prewarm.arena.deinit();
    const arena = prewarm.arena.allocator();
    const copies = try arena.alloc([]const u8, kept.len);
    for (copies, kept) |*copy, path| copy.* = try arena.dupe(u8, path);
    prewarm.paths = copies;

    const workers = @min(options.workers, WORKERS_MAX, @max(kept.len, 1));
    errdefer prewarm.cancel_and_join();
    for (0..workers) |slot| {
        prewarm.threads[slot] = std.Thread.spawn(
            .{},
            worker_main,
            .{ prewarm, @as(u32, @intCast(slot)) },
        ) catch
            return error.ThreadFailed;
        prewarm.thread_count += 1;
    }
    return prewarm;
}

/// Waits until every file is warmed (or the pre-warm was canceled).
pub fn wait(prewarm: *Prewarm) void {
    if (prewarm.joined) return;
    for (prewarm.threads[0..prewarm.thread_count]) |thread| thread.join();
    prewarm.joined = true;
}

/// Cancels the pre-warm, waits for the workers and frees it.
pub fn stop(prewarm: *Prewarm) void {
    prewarm.cancel_and_join();
    const gpa = prewarm.gpa;
    prewarm.arena.deinit();
    gpa.destroy(prewarm);
}

/// Asks the workers to stop after their current file; `wait` or `stop` joins them.
pub fn cancel(prewarm: *Prewarm) void {
    prewarm.stop_flag.store(true, .release);
}

pub fn stats(prewarm: *Prewarm) Stats {
    return .{
        .total = @intCast(prewarm.paths.len),
        .done = prewarm.done.load(.acquire),
        .cached = prewarm.outcomes.getPtr(.cached).load(.monotonic),
        .lowered = prewarm.outcomes.getPtr(.lowered).load(.monotonic),
        .skipped = prewarm.outcomes.getPtr(.skipped).load(.monotonic),
        .failed = prewarm.outcomes.getPtr(.failed).load(.monotonic),
        .canceled = prewarm.stop_flag.load(.acquire),
    };
}

fn cancel_and_join(prewarm: *Prewarm) void {
    prewarm.cancel();
    prewarm.wait();
}

fn worker_main(prewarm: *Prewarm, worker: u32) void {
    const total: u32 = @intCast(prewarm.paths.len);
    // Each turn takes a new index, so a worker runs at most `total` turns.
    while (!prewarm.stop_flag.load(.acquire)) {
        const index = prewarm.next.fetchAdd(1, .monotonic);
        if (index >= total) return;
        const outcome = prewarm.warmer.warm(worker, prewarm.paths[index], &prewarm.stop_flag);
        _ = prewarm.outcomes.getPtr(outcome).fetchAdd(1, .monotonic);
        _ = prewarm.done.fetchAdd(1, .release);
    }
}
