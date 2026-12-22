//! Rebuild & reload's build off the UI thread: `zig build` in ymir's source folder, its
//! standard output and error kept, and a flag that the frame loop reads (the reference's job:
//! src/rebuild/job_posix.odin). The state and the notes are
//! ui/app/services/Rebuild.zig. The runner is
//! a comptime parameter, so a test gives its own and no real build runs.
const std = @import("std");
const Rebuild = @import("ymir_app").Rebuild;

const Allocator = std.mem.Allocator;

/// More output than this per stream is no result (src/rebuild/rebuild.odin:11 keeps 1 MiB).
pub const OUTPUT_BYTES_MAX = 1 << 20;
/// A build that runs longer is stopped.
pub const TIMEOUT_MS = 30 * 60 * 1000;

/// What the build gave: `output` is its standard output then its standard error (owned).
pub const Outcome = struct {
    success: bool,
    output: []u8,
};

pub const RunError = error{ OutOfMemory, CannotRun };
pub const Run = fn (gpa: Allocator, io: std.Io, folder: []const u8) RunError!Outcome;

pub const Job = struct {
    gpa: Allocator,
    io: std.Io,
    folder_bytes: [Rebuild.SOURCE_BYTES_MAX]u8 = undefined,
    folder_len: u16 = 0,
    thread: std.Thread = undefined,
    ended_flag: std.atomic.Value(bool) = .init(false),
    done_event: std.Io.Event = .unset,
    result: RunError!Outcome = error.CannotRun,

    /// Starts `run` in `folder` on a thread of its own.
    pub fn start(
        comptime run: Run,
        gpa: Allocator,
        io: std.Io,
        folder: []const u8,
    ) (Allocator.Error || std.Thread.SpawnError || error{NameTooLong})!*Job {
        if (folder.len > Rebuild.SOURCE_BYTES_MAX) return error.NameTooLong;
        const job = try gpa.create(Job);
        errdefer gpa.destroy(job);
        job.* = .{ .gpa = gpa, .io = io };
        @memcpy(job.folder_bytes[0..folder.len], folder);
        job.folder_len = @intCast(folder.len);
        job.thread = try std.Thread.spawn(.{}, Entry(run).go, .{job});
        return job;
    }

    /// The build ended: `finish` does not wait.
    pub fn ended(job: *const Job) bool {
        return job.ended_flag.load(.acquire);
    }

    /// Waits for the thread and frees the job; the caller frees the outcome's output.
    pub fn finish(job: *Job) RunError!Outcome {
        job.thread.join();
        const result = job.result;
        job.gpa.destroy(job);
        return result;
    }
};

fn Entry(comptime run: Run) type {
    return struct {
        fn go(job: *Job) void {
            job.result = run(job.gpa, job.io, job.folder_bytes[0..job.folder_len]);
            job.ended_flag.store(true, .release);
            job.done_event.set(job.io);
        }
    };
}

/// The real runner: `zig build` in `folder`.
pub fn run_zig_build(gpa: Allocator, io: std.Io, folder: []const u8) RunError!Outcome {
    const result = std.process.run(gpa, io, .{
        .argv = &Rebuild.BUILD_ARGV,
        .cwd = .{ .path = folder },
        .stdout_limit = .limited(OUTPUT_BYTES_MAX),
        .stderr_limit = .limited(OUTPUT_BYTES_MAX),
        .timeout = @import("ymir_client").discover.timeout_of(io, TIMEOUT_MS),
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.CannotRun,
    };
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);
    const output = try std.mem.concat(gpa, u8, &.{ result.stdout, result.stderr });
    return .{ .success = result.term == .exited and result.term.exited == 0, .output = output };
}

const testing = std.testing;

fn fake_failure(gpa: Allocator, io: std.Io, folder: []const u8) RunError!Outcome {
    _ = io;
    if (!std.mem.eql(u8, folder, "/src/ymir")) return error.CannotRun;
    return .{ .success = false, .output = try gpa.dupe(u8, Rebuild.ZIG_BUILD_FAILURE) };
}

fn fake_missing(gpa: Allocator, io: std.Io, folder: []const u8) RunError!Outcome {
    _ = gpa;
    _ = io;
    _ = folder;
    return error.CannotRun;
}

fn wait_ended(job: *Job) !void {
    try job.done_event.waitTimeout(testing.io, .{
        .duration = .{ .clock = .awake, .raw = .fromSeconds(5) },
    });
    try testing.expect(job.ended());
}

// reference: src/rebuild/rebuild_test.odin:69 (test_jobs: a job ends, its output is read; a
// job that cannot start says so). The runner is a fake: no real build runs in a test.
test "rebuild job: the runner's outcome comes back to the loop off the UI thread" {
    const job = try Job.start(fake_failure, testing.allocator, testing.io, "/src/ymir");
    try wait_ended(job);
    const outcome = try job.finish();
    defer testing.allocator.free(outcome.output);
    try testing.expect(!outcome.success);
    try testing.expectEqualStrings(Rebuild.ZIG_BUILD_FAILURE, outcome.output);

    const missing = try Job.start(fake_missing, testing.allocator, testing.io, "/src/ymir");
    try wait_ended(missing);
    try testing.expectError(error.CannotRun, missing.finish());
}
