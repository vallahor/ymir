//! Folds the WAL of a runner's session.db after its process ended.
//!
//! A runner that closes folds its own WAL (`session.Writer.close`). A runner that was killed
//! never closes. The fold runs on `h.pool`, never on the loop thread, and takes the writer lock:
//! a new runner of the same session or run waits for it (`Runner.LOCK_WAIT_MS`).

const std = @import("std");
const host = @import("host.zig");
const paths = @import("../platform/paths.zig");
const session_module = @import("../session/session.zig");
const fold = session_module.fold;

/// The most folds at one time. An end that finds no slot leaves its WAL to the storage cleanup.
pub const JOBS: u32 = 4;

pub const Job = struct {
    in_use: bool = false,
    gen: u32 = 0,
    gpa: std.mem.Allocator = undefined,
    io: std.Io = undefined,
    /// The database; owned by the job.
    path: [:0]u8 = undefined,
    /// Null: the fold did not run, or it had no memory.
    result: ?fold.FileResult = null,
};

/// Queues the fold of the database of `id`, a session or a subagent run of project `project`.
pub fn submit(h: *host.Host, project: u32, folder: fold.Folder, id: []const u8) void {
    if (h.stopping or project >= h.projects.items.len) return;
    const root = h.projects.items[project].root;
    const slot: u32 = for (&h.wal_folds, 0..) |*job, index| {
        if (!job.in_use) break @intCast(index);
    } else return std.log.debug("host: no free slot to fold the WAL of {s}", .{id});
    const path = (switch (folder) {
        .sessions => session_module.db_path(h.gpa, root, id),
        .runs => session_module.run_db_path(h.gpa, root, id),
    }) catch |err| return std.log.warn("host: the WAL of {s} was not folded: {t}", .{ id, err });
    const job = &h.wal_folds[slot];
    job.* = .{
        .in_use = true,
        .gen = host.next_gen(job.gen),
        .gpa = h.gpa,
        .io = h.io,
        .path = path,
    };
    h.pool.submit(.{
        .run = run_job,
        .context = job,
        .token = host.token(.wal_fold, slot, job.gen, 0),
        .class = .background,
    }) catch |err| {
        std.log.warn("host: the WAL of {s} was not folded: {t}", .{ id, err });
        release_slot(job);
    };
}

pub fn complete(h: *host.Host, slot: u32, gen: u32) void {
    if (slot >= JOBS) return;
    const job = &h.wal_folds[slot];
    if (!job.in_use or job.gen != gen) return;
    defer release_slot(job);
    const result = job.result orelse return;
    if (result.outcome != .folded) return;
    std.log.info("host: folded the WAL of {s}: {d} bytes came back", .{
        job.path,
        result.before.total() -| result.after.total(),
    });
}

/// On shutdown the pool has stopped, including jobs that did not begin.
pub fn release_all(h: *host.Host) void {
    for (&h.wal_folds) |*job| {
        if (job.in_use) release_slot(job);
    }
}

fn release_slot(job: *Job) void {
    const gen = job.gen;
    job.gpa.free(job.path);
    job.* = .{ .gen = gen };
}

fn run_job(context: *anyopaque) void {
    const job: *Job = @ptrCast(@alignCast(context));
    job.result = fold.fold_file(job.gpa, job.io, job.path) catch |err| switch (err) {
        error.OutOfMemory => null,
    };
}

const testing = std.testing;

test "host wal fold: the end of a killed runner folds its WAL on the pool" {
    const gpa = testing.allocator;
    const io = testing.io;
    var fixture: @import("../session/fold_test.zig").Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const path = try fixture.killed_run("r_1");
    var clock: @import("../clock.zig").FakeClock = .{};
    var loop = try host.Loop.init(gpa, io, clock.clock(), .{});
    defer loop.deinit();
    var pool = try host.Pool.init(gpa, io, &loop, host.token(.pool_signal, 0, 0, 0), .{
        .threads = 1,
        .jobs_max = JOBS,
    });
    const no_starter = struct {
        fn start(_: *anyopaque, _: host.StartRequest) ?host.Started {
            return null;
        }
    };
    var h: host.Host = .{
        .gpa = gpa,
        .io = io,
        .loop = &loop,
        .pool = &pool,
        .config = .{
            .listen_dir = "",
            .starter = .{ .context = &loop, .vtable = &.{ .start = no_starter.start } },
            .build = "",
            .clock = clock.clock(),
        },
        .out = .init(gpa),
        .arena = .init(gpa),
    };
    defer h.arena.deinit();
    defer h.out.deinit();
    defer h.projects.deinit(gpa);
    defer release_all(&h);
    defer pool.deinit();
    try h.projects.append(gpa, .{ .root = fixture.root, .id = "fixture" });
    submit(&h, 0, .runs, "r_1");
    try testing.expect(h.wal_folds[0].in_use);
    // The loop thread takes the end of the job from the pool, as in `work.on_pool`.
    const deadline = std.Io.Timestamp.now(io, .awake).addDuration(.fromSeconds(10));
    while (h.wal_folds[0].in_use) {
        if (std.Io.Timestamp.now(io, .awake).nanoseconds > deadline.nanoseconds) {
            return error.TestTimedOut;
        }
        @import("work.zig").on_pool(&h);
        try io.sleep(.fromMilliseconds(1), .awake);
    }
    try testing.expectEqual(@as(u64, 0), fixture.disk(path).wal);
}
